//! Review suggestions: metadata that looks inconsistent across the library.
//!
//! Pure functions over `Book`s — nothing here touches the database or files.
//! Every result is a suggestion for the user to confirm, so the heuristics
//! favor finding real cases over never being wrong.

use std::collections::BTreeMap;

use crate::library::Book;
use crate::matching::normalize;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ReviewKind {
    /// One author under several spellings ("Iain Banks", "Iain M. Banks").
    AuthorSpelling,
    /// An author list with the wrong shape: one name stored as two authors,
    /// or two authors stored as one.
    AuthorSplit,
    /// One series under several names ("Culture", "The Culture").
    SeriesName,
    /// Series and number stuck in the title ("Hyperion 01 - Hyperion",
    /// "Title (Series, #3)", "Lazarus Vol. 1").
    SeriesInTitle,
    /// A series value that is not a series ("Novel", "SF Masterworks", the
    /// publisher). Applying clears series and number.
    SeriesJunk,
    /// A book Wikidata lists in a series, found by an online lookup. Applying
    /// sets the series, and the number if the book has none.
    SeriesFound,
    /// Books without a series by an author whose other books mostly have one.
    /// Applying sets the series; the card starts ungrouped, book by book.
    SeriesSibling,
    /// Books with no usable title or author, as one group.
    MissingIdentity,
    /// One book without a cover.
    MissingCover,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ReviewItem {
    pub book_id: i64,
    /// What this book has today: the author spelling, author list, series
    /// name or title the suggestion is about. Empty for the `Missing*` kinds.
    pub current: String,
    /// `AuthorSplit`: the complete author list the book should have.
    pub new_authors: Vec<String>,
    /// `SeriesInTitle`: the title without its series part (`None`: the title
    /// is the series name plus number and stays), and the number if any.
    pub new_title: Option<String>,
    /// `SeriesInTitle`, `SeriesFound`: the number the book has in the series.
    pub new_index: Option<f64>,
}

/// What an online lookup knows about one book's place in a series.
#[derive(Debug, Clone, uniffi::Record)]
pub struct OnlineSeries {
    pub book_id: i64,
    /// The work is on record without any series: not part of one, so no
    /// guessing it into one from its author's other books.
    pub standalone: bool,
    pub series: Vec<OnlineSeriesItem>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct OnlineSeriesItem {
    /// Wikidata item of the series; stable, so it keys the suggestion.
    pub qid: String,
    /// Every name of the series, for telling whether the library has it.
    pub names: Vec<String>,
    /// The names worth offering: the English one, then the book's language's.
    pub preferred: Vec<String>,
    pub index: Option<f64>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ReviewSuggestion {
    /// Stable across launches, so a skipped suggestion stays skipped.
    pub key: String,
    pub kind: ReviewKind,
    /// Names the group could end up with, best guess first. Empty when there
    /// is no name to choose.
    pub options: Vec<String>,
    pub items: Vec<ReviewItem>,
}

pub fn suggest(books: &[Book]) -> Vec<ReviewSuggestion> {
    suggest_with(books, &[], &[])
}

/// `online` is what lookups found; a book found online is not also suggested
/// from its title. `skipped` holds the keys of declined suggestions and of
/// declined books (`key#id`): those no longer claim their books.
pub fn suggest_with(books: &[Book], online: &[OnlineSeries], skipped: &[String]) -> Vec<ReviewSuggestion> {
    let claimed = |cards: &[ReviewSuggestion]| -> Vec<i64> {
        cards
            .iter()
            .filter(|s| !skipped.contains(&s.key))
            .flat_map(|s| s.items.iter().filter(|i| !skipped.contains(&format!("{}#{}", s.key, i.book_id))))
            .map(|i| i.book_id)
            .collect()
    };
    let found = series_found(books, online);
    let taken = claimed(&found);
    let mut out = author_spellings(books);
    out.extend(author_splits(books));
    out.extend(series_names(books));
    out.extend(found);
    let titled = series_in_titles(books, &taken);
    let taken: Vec<i64> = taken.into_iter().chain(claimed(&titled)).collect();
    out.extend(series_siblings(books, online, &taken));
    out.extend(titled);
    out.extend(series_junk(books));
    out.extend(missing(books));
    out
}

fn item(book: &Book, current: &str) -> ReviewItem {
    ReviewItem {
        book_id: book.id,
        current: current.to_string(),
        new_authors: Vec::new(),
        new_title: None,
        new_index: None,
    }
}

fn is_unknown(author: &str) -> bool {
    author.trim().is_empty() || author.trim().eq_ignore_ascii_case("unknown")
}

/// Comparison form of an author name: lowercase alphanumerics, with initials
/// after the first word dropped, so "Iain M. Banks" equals "Iain Banks" and
/// "Clifford D Simak" equals "Clifford D. Simak". The first word is kept even
/// when it is an initial, or "J. Smith" and "K. Smith" would collapse.
fn author_key(name: &str) -> String {
    name.split(|c: char| c.is_whitespace() || c == '.')
        .map(normalize)
        .filter(|t| !t.is_empty())
        .enumerate()
        .filter(|(i, t)| *i == 0 || t.chars().count() > 1)
        .map(|(_, t)| t)
        .collect()
}

/// Equal, or one insertion, deletion or substitution apart ("Philip"/"Phillip").
fn within_one_edit(a: &str, b: &str) -> bool {
    let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    let (short, long) = if a.len() <= b.len() { (&a, &b) } else { (&b, &a) };
    let same = short.iter().zip(long.iter()).take_while(|(x, y)| x == y).count();
    match long.len() - short.len() {
        0 => same == short.len() || short[same + 1..] == long[same + 1..],
        1 => short[same..] == long[same + 1..],
        _ => false,
    }
}

fn same_author(a: &str, b: &str) -> bool {
    // Short keys are too easy to hit by accident ("Homer" vs "Hower").
    a == b || (a.chars().count().min(b.chars().count()) >= 6 && within_one_edit(a, b))
}

/// Whether two spellings can be one person, for judging an online match.
#[uniffi::export]
pub fn same_person(a: String, b: String) -> bool {
    let (a, b) = (author_key(&a), author_key(&b));
    !a.is_empty() && same_author(&a, &b)
}

/// Whether a series value is not a series (a kind of book, an imprint).
#[uniffi::export]
pub fn is_junk_series_name(name: String) -> bool {
    is_junk_series(&name, &[])
}

/// Every distinct author name with the books carrying it, in name order.
fn books_by_author(books: &[Book]) -> BTreeMap<&str, Vec<&Book>> {
    let mut names: BTreeMap<&str, Vec<&Book>> = BTreeMap::new();
    for book in books {
        for author in book.authors.iter().filter(|a| !is_unknown(a)) {
            names.entry(author).or_default().push(book);
        }
    }
    names
}

/// Most-used name first; the longer one wins a tie, as the fuller form.
fn rank<'a>(names: impl Iterator<Item = (&'a str, usize)>) -> Vec<String> {
    let mut names: Vec<_> = names.collect();
    names.sort_by(|a, b| b.1.cmp(&a.1).then(b.0.len().cmp(&a.0.len())).then(a.0.cmp(b.0)));
    names.into_iter().map(|(name, _)| name.to_string()).collect()
}

fn author_spellings(books: &[Book]) -> Vec<ReviewSuggestion> {
    let names = books_by_author(books);
    // ponytail: greedy clustering against each cluster's first key, O(n²) over
    // distinct authors. Fine for thousands; index by key if it ever shows up.
    let mut clusters: Vec<(String, Vec<&str>)> = Vec::new();
    for name in names.keys() {
        let key = author_key(name);
        if key.is_empty() {
            continue;
        }
        match clusters.iter_mut().find(|(k, _)| same_author(k, &key)) {
            Some((_, members)) => members.push(name),
            None => clusters.push((key, vec![name])),
        }
    }
    clusters
        .into_iter()
        .filter(|(_, members)| members.len() > 1)
        .map(|(key, members)| ReviewSuggestion {
            key: format!("author:{key}"),
            kind: ReviewKind::AuthorSpelling,
            options: rank(members.iter().map(|m| (*m, names[m].len()))),
            items: members
                .iter()
                .flat_map(|m| names[m].iter().map(move |book| item(book, m)))
                .collect(),
        })
        .collect()
}

fn author_splits(books: &[Book]) -> Vec<ReviewSuggestion> {
    let names = books_by_author(books);
    // Only suggest a reshaped list when part of it is already a known author:
    // "Simon and Schuster" or two one-word authors can be legitimate.
    let known = |key: &str, not: &str| {
        names.keys().find(|n| **n != not && n.contains(' ') && author_key(n) == key).copied()
    };
    let mut groups: BTreeMap<String, (Vec<String>, Vec<&Book>)> = BTreeMap::new();
    for book in books {
        let fixed = split_combined(&book.authors, &known).or_else(|| join_split(&book.authors, &names));
        if let Some(fixed) = fixed {
            let entry = groups.entry(book.authors.join(", ")).or_insert((fixed, Vec::new()));
            entry.1.push(book);
        }
    }
    groups
        .into_iter()
        .map(|(current, (fixed, books))| ReviewSuggestion {
            key: format!("split:{}", normalize(&current)),
            kind: ReviewKind::AuthorSplit,
            options: vec![fixed.join(", ")],
            items: books
                .iter()
                .map(|book| ReviewItem { new_authors: fixed.clone(), ..item(book, &current) })
                .collect(),
        })
        .collect()
}

/// "Peter Lynch and John Rothchild" as one author → two authors.
fn split_combined<'a>(
    authors: &[String],
    known: &impl Fn(&str, &str) -> Option<&'a str>,
) -> Option<Vec<String>> {
    let mut changed = false;
    let mut out = Vec::new();
    for author in authors {
        let parts: Vec<&str> = [" and ", " & "]
            .iter()
            .find(|sep| author.contains(**sep))
            .map(|sep| author.split(sep).map(str::trim).collect())
            .unwrap_or_default();
        let matches: Vec<Option<&str>> =
            parts.iter().map(|p| known(&author_key(p), author)).collect();
        if parts.len() > 1 && parts.iter().all(|p| !p.is_empty()) && matches.iter().any(Option::is_some) {
            changed = true;
            // Prefer the spelling the library already uses.
            out.extend(parts.iter().zip(matches).map(|(p, m)| m.unwrap_or(p).to_string()));
        } else {
            out.push(author.clone());
        }
    }
    changed.then_some(out)
}

/// "Sapkowski" + "Andrzej" as two authors → the known "Andrzej Sapkowski".
fn join_split(authors: &[String], names: &BTreeMap<&str, Vec<&Book>>) -> Option<Vec<String>> {
    if authors.len() < 2 || authors.iter().any(|a| a.contains(' ')) {
        return None;
    }
    let words = |parts: &mut dyn Iterator<Item = &str>| {
        let mut words: Vec<String> = parts.map(normalize).collect();
        words.sort();
        words
    };
    let mine = words(&mut authors.iter().map(String::as_str));
    names
        .keys()
        .find(|name| name.contains(' ') && words(&mut name.split_whitespace()) == mine)
        .map(|name| vec![name.to_string()])
}

/// Comparison form of a series name: a leading article and a trailing
/// "series" don't make it a different series.
fn series_key(name: &str) -> String {
    let lower = name.trim().to_lowercase();
    let lower = lower.strip_suffix(" series").unwrap_or(&lower);
    let bare = ["the ", "a ", "an ", "der ", "die ", "das "]
        .iter()
        .find_map(|article| lower.strip_prefix(article))
        .unwrap_or(lower);
    normalize(bare)
}

/// Every distinct series name with the books carrying it, grouped by key.
fn series_by_key(books: &[Book]) -> BTreeMap<String, BTreeMap<&str, Vec<&Book>>> {
    let mut groups: BTreeMap<String, BTreeMap<&str, Vec<&Book>>> = BTreeMap::new();
    for book in books {
        let Some(series) = book.series.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        let key = series_key(series);
        if !key.is_empty() {
            groups.entry(key).or_default().entry(series).or_default().push(book);
        }
    }
    groups
}

fn series_names(books: &[Book]) -> Vec<ReviewSuggestion> {
    series_by_key(books)
        .into_iter()
        .filter(|(_, names)| names.len() > 1)
        .map(|(key, names)| ReviewSuggestion {
            key: format!("series:{key}"),
            kind: ReviewKind::SeriesName,
            options: rank(names.iter().map(|(name, books)| (*name, books.len()))),
            items: names
                .iter()
                .flat_map(|(name, books)| books.iter().map(move |book| item(book, name)))
                .collect(),
        })
        .collect()
}

/// Words dropped from the end of a parsed series name: they count a book.
const NAME_TAIL_WORDS: &[&str] =
    &["book", "vol", "volume", "band", "bd", "tome", "tomo", "deel", "libro", "livre", "no", "nr", "#"];

/// A series name as parsed in front of a number: without the trailing
/// `,.;:` and the volume word that counted the book ("Sandman Vol.").
/// Also says whether such a word (not a lone `#`) was there.
fn clean_name(name: &str) -> (&str, bool) {
    let mut name = name.trim_end_matches(|c: char| c.is_whitespace() || ",.;:".contains(c));
    let mut counted = false;
    while let Some((head, last)) = name.rsplit_once(char::is_whitespace) {
        let last = last.trim_end_matches('.').to_lowercase();
        if !NAME_TAIL_WORDS.contains(&last.as_str()) {
            break;
        }
        counted |= last != "#";
        name = head.trim_end_matches(|c: char| c.is_whitespace() || ",.;:-–—".contains(c));
    }
    (name, counted)
}

/// A parsed series, number and title, and whether the shape is weak enough
/// ("Apollo 13: …", "Rule #1") to need the library's backing.
struct Split {
    name: String,
    index: f64,
    title: String,
    weak: bool,
}

/// Split "Hyperion 01 - Hyperion", "Hyperion 2: The Fall of Hyperion",
/// "Author - Series 01 - Title" or "Série (Livre 1) - Titre".
fn split_series_title(title: &str) -> Option<Split> {
    let mut seps: Vec<(usize, &str)> =
        [" - ", ": "].iter().flat_map(|sep| title.match_indices(sep)).collect();
    seps.sort();
    seps.into_iter().find_map(|(at, sep)| {
        let rest = title[at + sep.len()..].trim();
        let head = title[..at].trim_end();
        // "Série (Livre 1)": the number sits in a bracket after the name.
        let bracketed = trailing_group(head).and_then(|(before, inner)| {
            let (word, number) = inner.trim().rsplit_once(char::is_whitespace)?;
            let counts = NAME_TAIL_WORDS.contains(&word.trim_end_matches('.').to_lowercase().as_str());
            (counts && !before.is_empty()).then_some((before, number))
        });
        let (name, number) = match bracketed {
            Some(found) => found,
            None => head.rsplit_once(char::is_whitespace)?,
        };
        let number = number.trim_start_matches('#');
        // Two digits at most: "Fahrenheit 451: …" is not book 451 of a series.
        if rest.is_empty() || number.is_empty() || number.len() > 2 {
            return None;
        }
        let index: u32 = number.parse().ok()?;
        // Drop a volume word, then a leading "Author - ".
        let (name, counted) = clean_name(name);
        let name = name.rsplit(" - ").next().unwrap_or(name).trim();
        let weak = bracketed.is_none() && !counted && !(number.len() == 2 && number.starts_with('0'));
        (!name.is_empty()).then(|| Split { name: name.to_string(), index: f64::from(index), title: rest.to_string(), weak })
    })
}

/// Words that count a book within a series, never name one.
const VOLUME_WORDS: &[&str] =
    &["book", "vol", "volume", "band", "bd", "tome", "tomo", "deel", "libro", "livre"];
/// Words that also make a poor series name on their own.
const NOT_NAMES: &[&str] = &["part", "teil", "folge", "chapter"];
/// A range or a bundle covers several books, not one.
const OMNIBUS_WORDS: &[&str] = &["omnibus", "complete", "collection", "box"];

/// Words that dress a series name in a title suffix.
const SUFFIX_FILLER: &[&str] =
    &["a", "an", "the", "novel", "novella", "book", "story", "brand", "new", "of", "series", "saga"];

struct InTitle {
    name: String,
    index: Option<f64>,
    /// `None`: the title is the series name and number, and stays.
    title: Option<String>,
    /// A bare or `#` number: only a series when the library backs it.
    weak: bool,
}

fn is_omnibus(text: &str) -> bool {
    let chars: Vec<char> = text.chars().collect();
    chars.windows(3).any(|w| w[0].is_numeric() && "-–—".contains(w[1]) && w[2].is_numeric())
        || words(text).iter().any(|w| OMNIBUS_WORDS.contains(&w.as_str()))
}

fn valid_series_name(name: &str) -> bool {
    let words = words(name);
    let only_volume = words.iter().all(|w| VOLUME_WORDS.contains(&w.as_str()) || NOT_NAMES.contains(&w.as_str()));
    !words.is_empty() && !only_volume && words.last().is_some_and(|w| w != "of")
        && !name.contains('#') && !is_omnibus(name) && !is_junk_series(name, &[])
}

/// Split a trailing number off "Series Book 3", "Series, #3" or "第3巻": the
/// number needs a `#` or a volume word, or is a bare one when `bare` ("Series 3"
/// inside parentheses; "Fahrenheit 451" is not volume 451). The last value
/// says the number had only a `#`, no volume word.
fn split_volume(text: &str, bare: bool) -> Option<(String, f64, bool)> {
    let text: String = text
        .chars()
        .map(|c| match c {
            '０'..='９' => char::from(b'0' + (c as u32 - '０' as u32) as u8),
            c => c,
        })
        .collect();
    let text = text.trim_end();
    let mut hashed = false;
    let (head, num, limit) = if let Some(body) = text.strip_suffix(['巻', '卷']) {
        let (head, num) = body.split_at(body.trim_end_matches(|c: char| c.is_ascii_digit()).len());
        (head.strip_suffix('第')?, num, 4)
    } else {
        let (head, tok) = text.rsplit_once(char::is_whitespace)?;
        let (rest, prev) = head.trim_end().rsplit_once(char::is_whitespace).unwrap_or(("", head));
        if let Some(num) = tok.strip_prefix('#') {
            hashed = true;
            (head, num, 4)
        } else if VOLUME_WORDS.contains(&prev.trim_end_matches('.').to_lowercase().as_str()) {
            (rest, tok, 4)
        } else if bare {
            (head, tok, 2)
        } else {
            return None;
        }
    };
    let (int, frac) = num.split_once('.').unwrap_or((num, ""));
    let digits = |s: &str| s.chars().all(|c| c.is_ascii_digit());
    if int.is_empty() || int.len() > limit || !digits(int) || !digits(frac) {
        return None;
    }
    let name = head.trim_end_matches(|c: char| c.is_whitespace() || ",:;-–—(".contains(c));
    let name = clean_name(name).0;
    valid_series_name(name).then_some((name.to_string(), num.parse().ok()?, hashed))
}

/// "Title (Series, #3)" → the text before and inside a trailing bracket pair.
fn trailing_group(title: &str) -> Option<(&str, &str)> {
    let body = title.trim_end().strip_suffix([')', ']', '）', '］'])?;
    let at = body.rfind(['(', '[', '（', '［'])?;
    let open = body[at..].chars().next()?.len_utf8();
    Some((body[..at].trim_end(), &body[at + open..]))
}

/// A series name's words without its article and trailing "series".
fn name_words(name: &str) -> Vec<String> {
    let mut words = words(name);
    if words.len() > 1 && ["the", "a", "an", "der", "die", "das"].contains(&words[0].as_str()) {
        words.remove(0);
    }
    if words.len() > 1 && words.last().is_some_and(|w| w == "series") {
        words.pop();
    }
    words
}

fn has_series(book: &Book) -> bool {
    book.series.as_deref().is_some_and(|s| !s.trim().is_empty() && !is_junk_series(s, &[]))
}

/// The first shape that fits: "Series 01 - Title", "Title (Series, #3)",
/// "Title (Series)" or "Title: A Series Novel" for a series the library
/// already has, "Series Vol. 3".
fn parse_series_title(book: &Book, library: &BTreeMap<String, BTreeMap<&str, Vec<&Book>>>) -> Option<InTitle> {
    let title = book.title.as_str();
    let known = |name: &str| {
        library.get(&series_key(name)).filter(|names| names.keys().all(|n| !is_junk_series(n, &[])))
    };
    if let Some(Split { name, index, title: rest, weak }) =
        split_series_title(title).filter(|s| valid_series_name(&s.name))
    {
        return Some(InTitle { name, index: Some(index), title: Some(rest), weak });
    }
    if let Some((head, inner)) = trailing_group(title).filter(|(h, i)| !h.is_empty() && !is_omnibus(i)) {
        // "(Discworld, #8; City Watch, #1)": the first series is the main one.
        let inner = inner.split(';').next().unwrap_or(inner);
        if let Some((name, index, _)) = split_volume(inner, true) {
            // "(Discworld Novel 1)": the name is the series.
            let (words, last) = name.rsplit_once(' ').unwrap_or(("", &name));
            let name = if !words.is_empty() && ["novel", "roman"].contains(&last.to_lowercase().as_str()) {
                words.trim_end().to_string()
            } else {
                name
            };
            if valid_series_name(&name) {
                return Some(InTitle { name, index: Some(index), title: Some(head.into()), weak: false });
            }
        }
        if known(inner).is_some() && !has_series(book) {
            return Some(InTitle { name: inner.trim().into(), index: None, title: Some(head.into()), weak: false });
        }
    }
    let mine: Vec<String> = book.authors.iter().map(|a| author_key(a)).filter(|k| !k.is_empty()).collect();
    let by_author = library
        .iter()
        .filter(|(_, names)| names.keys().all(|n| !is_junk_series(n, &[])))
        .filter(|(_, names)| {
            names.values().flatten().flat_map(|b| &b.authors).any(|a| mine.contains(&author_key(a)))
        })
        .map(|(_, names)| rank(names.iter().map(|(n, books)| (*n, books.len()))).remove(0))
        .collect::<Vec<_>>();
    for sep in ["--", " - ", ": ", " — "] {
        for (at, _) in title.match_indices(sep) {
            let (head, tail) = (title[..at].trim_end(), &title[at + sep.len()..]);
            let tail_words = words(tail);
            let best = by_author
                .iter()
                .map(|name| (name, name_words(name)))
                .filter(|(_, w)| !w.is_empty() && w.iter().all(|w| tail_words.contains(w)))
                // The tail is the series and its dressing ("The Brand New … Novella"),
                // not a title of its own ("Star Wars: Thrawn").
                .filter(|(_, w)| {
                    let rest: Vec<_> = tail_words.iter().filter(|t| !w.contains(t)).collect();
                    !rest.is_empty() && rest.iter().all(|t| SUFFIX_FILLER.contains(&t.as_str()))
                })
                .max_by_key(|(_, w)| w.len());
            if let (Some((name, _)), false) = (best, head.is_empty() || is_omnibus(tail)) {
                return Some(InTitle { name: name.clone(), index: None, title: Some(head.into()), weak: false });
            }
        }
    }
    if let Some((name, index, hashed)) = split_volume(title, false) {
        return Some(InTitle { name, index: Some(index), title: None, weak: hashed });
    }
    // "Series, Vol. 1 (1)": the same number again in a bracket.
    let (head, inner) = trailing_group(title)?;
    let (name, index, _) = split_volume(head, false)?;
    (inner.trim().parse::<f64>().ok() == Some(index))
        .then_some(InTitle { name, index: Some(index), title: None, weak: false })
}

fn series_in_titles(books: &[Book], taken: &[i64]) -> Vec<ReviewSuggestion> {
    let library = series_by_key(books);
    let parsed: Vec<_> = books
        .iter()
        .filter(|b| !taken.contains(&b.id))
        .filter_map(|b| parse_series_title(b, &library).map(|p| (b, p)))
        .collect();
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    for (_, p) in &parsed {
        *seen.entry(series_key(&p.name)).or_default() += 1;
    }
    let mut groups: BTreeMap<String, (String, Vec<ReviewItem>, Vec<&Book>)> = BTreeMap::new();
    for (book, InTitle { name, index, title, weak }) in parsed {
        let key = series_key(&name);
        // "Apollo 13: …" is a series only with company: the library has the
        // series already, or another book parses to it.
        if weak && !library.contains_key(&key) && seen[&key] < 2 {
            continue;
        }
        // A kept title has nothing left to change once the series is recorded.
        // Nor when it has another series and a number: nothing to add there.
        let numbered = book.series_index.is_some()
            && (has_series(book) && title.is_none()
                || book.series.as_deref().is_some_and(|s| series_key(s) == key));
        if key.is_empty() || (title.is_none() && numbered) {
            continue;
        }
        let entry = groups.entry(key).or_insert((name, Vec::new(), Vec::new()));
        entry.1.push(ReviewItem { new_title: title, new_index: index, ..item(book, &book.title) });
        entry.2.push(book);
    }
    groups
        .into_iter()
        .map(|(key, (parsed, mut items, books))| {
            // Offer the series these books already carry first, then other
            // spellings in the library, then the name found in the title.
            let mut own: BTreeMap<&str, usize> = BTreeMap::new();
            for series in books.iter().filter_map(|b| b.series.as_deref()).map(str::trim) {
                if !series.is_empty() && !is_junk_series(series, &[]) {
                    *own.entry(series).or_default() += 1;
                }
            }
            let mut options = rank(own.into_iter());
            options.extend(library.get(&key).into_iter().flatten().map(|(name, _)| name.to_string()));
            options.push(parsed);
            let mut seen = Vec::new();
            options.retain(|o| !seen.contains(o) && { seen.push(o.clone()); true });
            items.sort_by(|a, b| a.new_index.partial_cmp(&b.new_index).unwrap_or(std::cmp::Ordering::Equal));
            ReviewSuggestion { key: format!("title:{key}"), kind: ReviewKind::SeriesInTitle, options, items }
        })
        .collect()
}

/// Books an online lookup placed in a series. A book already in a series only
/// gets its number, and only from the same series: a lookup never replaces one.
fn series_found(books: &[Book], online: &[OnlineSeries]) -> Vec<ReviewSuggestion> {
    let library = series_by_key(books);
    let in_library = |item: &OnlineSeriesItem| {
        item.names.iter().map(|n| series_key(n)).find(|k| {
            library.get(k).is_some_and(|names| names.keys().all(|n| !is_junk_series(n, &[])))
        })
    };
    let mut groups: BTreeMap<&str, (&OnlineSeriesItem, Vec<ReviewItem>)> = BTreeMap::new();
    for found in online {
        let Some(book) = books.iter().find(|b| b.id == found.book_id) else { continue };
        let own = has_series(book).then(|| series_key(book.series.as_deref().unwrap_or_default()));
        if own.is_some() && book.series_index.is_some() {
            continue;
        }
        let mut usable = found.series.iter().filter(|i| i.names.iter().any(|n| !n.trim().is_empty()));
        let chosen = match &own {
            // Only the series it already has; all it can gain is the number.
            Some(own) => usable
                .find(|i| i.index.is_some() && i.names.iter().any(|n| series_key(n) == *own)),
            // A series the library has, else one that numbers the book.
            None => usable.min_by_key(|i| (in_library(i).is_none(), i.index.is_none())),
        };
        let Some(chosen) = chosen else { continue };
        let current = if own.is_some() { book.series.as_deref().unwrap_or_default().trim() } else { "" };
        groups
            .entry(&chosen.qid)
            .or_insert((chosen, Vec::new()))
            .1
            .push(ReviewItem { new_index: chosen.index, ..item(book, current) });
    }
    groups
        .into_iter()
        .filter_map(|(qid, (chosen, mut items))| {
            // The spelling the library already uses, then the series' own names.
            let own = in_library(chosen)
                .and_then(|key| rank(library[&key].iter().map(|(n, b)| (*n, b.len()))).into_iter().next());
            // A series without an English or book-language name still has one.
            let fallback = chosen.names.iter().find(|n| !n.trim().is_empty()).cloned();
            let mut options: Vec<String> = own
                .into_iter()
                .chain(chosen.preferred.iter().cloned())
                .chain(fallback.filter(|_| chosen.preferred.is_empty()))
                .filter(|o| !o.trim().is_empty())
                .collect();
            let mut seen = Vec::new();
            options.retain(|o| !seen.contains(o) && { seen.push(o.clone()); true });
            items.sort_by(|a, b| a.new_index.partial_cmp(&b.new_index).unwrap_or(std::cmp::Ordering::Equal));
            (!options.is_empty())
                .then(|| ReviewSuggestion { key: format!("found:{qid}"), kind: ReviewKind::SeriesFound, options, items })
        })
        .collect()
}

/// Books with no series by an author whose books mostly have one. Only a
/// guess, so one card per author, started ungrouped. Books other cards claim
/// and books known to stand alone count on neither side.
fn series_siblings(books: &[Book], online: &[OnlineSeries], taken: &[i64]) -> Vec<ReviewSuggestion> {
    let standalone: Vec<i64> = online.iter().filter(|o| o.standalone).map(|o| o.book_id).collect();
    let mut authors: BTreeMap<String, (Vec<&str>, Vec<&Book>)> = BTreeMap::new();
    for book in books.iter().filter(|b| !taken.contains(&b.id) && !standalone.contains(&b.id)) {
        let Some(key) = book.authors.first().map(|a| author_key(a)).filter(|k| !k.is_empty()) else {
            continue;
        };
        let entry = authors.entry(key).or_default();
        if has_series(book) {
            entry.0.push(book.series.as_deref().unwrap_or_default().trim());
        } else {
            entry.1.push(book);
        }
    }
    authors
        .into_iter()
        .filter(|(_, (series, unset))| !unset.is_empty() && (series.len() >= unset.len() || series.len() >= 2 && series.len() * 3 >= unset.len()))
        .map(|(key, (series, unset))| {
            let mut names: BTreeMap<&str, usize> = BTreeMap::new();
            for name in series {
                *names.entry(name).or_default() += 1;
            }
            ReviewSuggestion {
                key: format!("sibling:{key}"),
                kind: ReviewKind::SeriesSibling,
                options: rank(names.into_iter()),
                // `current` is the junk series being replaced, if any.
                items: unset.into_iter().map(|b| item(b, b.series.as_deref().unwrap_or_default().trim())).collect(),
            }
        })
        .collect()
}

/// Whole values that name a kind of book, not a series.
const JUNK_SERIES: [&str; 21] = [
    "novel", "novels", "a novel", "fiction", "book", "books", "ebook", "roman", "romane",
    "roman policier", "novela", "stories", "short stories", "collection", "series",
    "standalone", "stand alone", "unknown", "none", "na", "untitled",
];

/// Words that name an imprint's line, not a story ("SF Masterworks", "Penguin Classics").
const IMPRINT_WORDS: [&str; 9] =
    ["masterworks", "classics", "press", "publishing", "verlag", "editions", "imprint", "library", "edition"];

fn words(text: &str) -> Vec<String> {
    text.to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

/// A series value that describes the book, the imprint or the publisher.
/// `publishers` are those of the books carrying it; most of them must match,
/// or one wrong publisher would condemn a real series.
fn is_junk_series(name: &str, publishers: &[&str]) -> bool {
    let words = words(name);
    JUNK_SERIES.contains(&words.join(" ").as_str())
        || words.iter().any(|w| IMPRINT_WORDS.contains(&w.as_str()))
        || publishers.iter().filter(|p| series_key(p) == series_key(name)).count() * 2 > publishers.len()
}

fn series_junk(books: &[Book]) -> Vec<ReviewSuggestion> {
    series_by_key(books)
        .into_iter()
        .filter_map(|(key, names)| {
            let publishers: Vec<&str> = names
                .values()
                .flatten()
                .map(|b| b.publisher.as_deref().unwrap_or_default())
                .collect();
            let junk = names.keys().any(|name| is_junk_series(name, &publishers));
            junk.then(|| ReviewSuggestion {
                key: format!("junk:{key}"),
                kind: ReviewKind::SeriesJunk,
                options: rank(names.iter().map(|(name, books)| (*name, books.len()))).into_iter().take(1).collect(),
                items: names
                    .iter()
                    .flat_map(|(name, books)| books.iter().map(move |book| item(book, name)))
                    .collect(),
            })
        })
        .collect()
}

fn missing(books: &[Book]) -> Vec<ReviewSuggestion> {
    let no_identity = |book: &&Book| {
        let digits = book.title.chars().filter(|c| *c != '-').all(|c| c.is_ascii_digit());
        book.authors.iter().all(|a| is_unknown(a)) || digits
    };
    let no_cover = |book: &&Book| {
        book.cover_path.as_deref().unwrap_or_default().is_empty() && !no_identity(book)
    };
    let group = |name: &str, kind, found: Vec<&Book>| {
        // The newest book is part of the key: skipping the group hides it
        // until another book joins, not forever.
        let newest = found.iter().map(|b| b.id).max()?;
        Some(ReviewSuggestion {
            key: format!("missing:{name}:{newest}"),
            kind,
            options: Vec::new(),
            items: found.iter().map(|book| item(book, "")).collect(),
        })
    };
    let identity = group("identity", ReviewKind::MissingIdentity, books.iter().filter(no_identity).collect());
    // A cover is a per-book decision, so each coverless book stands alone.
    let covers = books.iter().filter(no_cover).filter_map(|book| group("cover", ReviewKind::MissingCover, vec![book]));
    identity.into_iter().chain(covers).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn book(id: i64, title: &str, authors: &[&str], series: Option<&str>) -> Book {
        Book {
            id,
            title: title.into(),
            authors: authors.iter().map(|a| a.to_string()).collect(),
            series: series.map(str::to_string),
            series_index: None,
            cover_path: Some("cover".into()),
            file_path: String::new(),
            format: "epub".into(),
            isbn: None,
            language: None,
            publisher: None,
            description: None,
            page_count: 0,
            added_at: String::new(),
        }
    }

    fn of(kind: ReviewKind, books: &[Book]) -> Vec<ReviewSuggestion> {
        suggest(books).into_iter().filter(|s| s.kind == kind).collect()
    }

    #[test]
    fn groups_author_spellings_and_ranks_the_likely_name_first() {
        let books = [
            book(1, "Matter", &["Iain M. Banks"], None),
            book(2, "Excession", &["Iain Banks"], None),
            book(3, "Consider Phlebas", &["Iain M. Banks"], None),
            book(4, "City", &["Clifford D Simak"], None),
            book(5, "Way Station", &["Clifford D. Simak"], None),
            book(6, "Martian Time Slip", &["Philip Dick"], None),
            book(7, "The Minority Report", &["Phillip Dick"], None),
            book(8, "Hyperion", &["Dan Simmons"], None),
            book(9, "The Iliad", &["Homer"], None),
            book(10, "Untitled", &["Hower"], None),
        ];
        let found = of(ReviewKind::AuthorSpelling, &books);
        let options: Vec<_> = found.iter().map(|s| s.options.clone()).collect();
        assert_eq!(
            options,
            [
                vec!["Clifford D. Simak", "Clifford D Simak"],
                vec!["Iain M. Banks", "Iain Banks"],
                vec!["Phillip Dick", "Philip Dick"],
            ]
        );
        let banks = &found[1];
        assert_eq!(banks.key, "author:iainbanks");
        assert_eq!(banks.items.len(), 3);
        assert!(banks.items.iter().any(|i| i.book_id == 2 && i.current == "Iain Banks"));
    }

    #[test]
    fn reshapes_author_lists_only_around_a_known_author() {
        let books = [
            book(1, "Beating the Street", &["Peter Lynch", "John Rothchild"], None),
            book(2, "Learn to Earn", &["Peter Lynch and John Rothchild"], None),
            book(3, "Die Dame vom See", &["Sapkowski", "Andrzej"], None),
            book(4, "Feuertaufe", &["Andrzej Sapkowski"], None),
            book(5, "A History", &["Simon and Schuster"], None),
            book(6, "Dialogues", &["Plato", "Homer"], None),
        ];
        let found = of(ReviewKind::AuthorSplit, &books);
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].items[0].book_id, 2);
        assert_eq!(found[0].items[0].new_authors, ["Peter Lynch", "John Rothchild"]);
        assert_eq!(found[1].items[0].book_id, 3);
        assert_eq!(found[1].items[0].new_authors, ["Andrzej Sapkowski"]);
        assert_eq!(found[1].items[0].current, "Sapkowski, Andrzej");
    }

    #[test]
    fn groups_series_that_differ_by_an_article() {
        let books = [
            book(1, "Rivers of London", &["Ben Aaronovitch"], Some("Rivers of London")),
            book(2, "Moon Over Soho", &["Ben Aaronovitch"], Some("Rivers of London")),
            book(3, "Favorite Uncle", &["Ben Aaronovitch"], Some("The Rivers of London")),
            book(4, "Feuertaufe", &["Andrzej Sapkowski"], Some("Der Hexer")),
            book(5, "Das Erbe der Elfen", &["Andrzej Sapkowski"], Some("Geralt-Saga")),
        ];
        let found = of(ReviewKind::SeriesName, &books);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].options, ["Rivers of London", "The Rivers of London"]);
        assert_eq!(found[0].items.len(), 3);
    }

    #[test]
    fn finds_series_in_titles_and_prefers_the_series_already_set() {
        assert_eq!(
            split_series_title("Culture #06 - Look to Windward").map(|s| (s.name, s.index, s.title)),
            Some(("Culture".into(), 6.0, "Look to Windward".into()))
        );
        assert_eq!(
            split_series_title("Jemisin, N. K. - The Broken Earth 01 - The Fifth Season").map(|s| (s.name, s.index, s.title)),
            Some(("The Broken Earth".into(), 1.0, "The Fifth Season".into()))
        );
        for plain in [
            "The 4-Hour Workweek: Escape 9–5, Live Anywhere - Expanded and Updated",
            "Fahrenheit 451: A Novel",
            "2001: A Space Odyssey",
            "Atomic Habits: Tiny Changes, Remarkable Results",
        ] {
            assert!(split_series_title(plain).is_none(), "{plain}");
        }

        let books = [
            book(1, "Hyperion 2: The Fall of Hyperion", &["Dan Simmons"], Some("Hyperion Cantos")),
            book(2, "Hyperion 01 - Hyperion", &["Dan Simmons"], None),
        ];
        let found = of(ReviewKind::SeriesInTitle, &books);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].options, ["Hyperion Cantos", "Hyperion"]);
        let titles: Vec<_> = found[0].items.iter().map(|i| i.new_title.clone().unwrap()).collect();
        assert_eq!(titles, ["Hyperion", "The Fall of Hyperion"]);
    }

    fn parsed(title: &str, library: &[Book]) -> Option<(String, Option<f64>, Option<String>)> {
        let target = book(99, title, &["Frank Herbert"], None);
        let found = parse_series_title(&target, &series_by_key(library))?;
        Some((found.name, found.index, found.title))
    }

    #[test]
    fn reads_series_from_common_title_conventions() {
        let shelf = [
            book(1, "Dune", &["Frank Herbert"], Some("Dune Chronicles")),
            book(2, "Emma", &["Jane Austen"], Some("Penguin Classics")),
        ];
        let some = |name: &str, index: Option<f64>, title: Option<&str>| {
            Some((name.to_string(), index, title.map(str::to_string)))
        };
        for (title, want) in [
            ("Culture 03 - Look to Windward", some("Culture", Some(3.0), Some("Look to Windward"))),
            ("Dune Messiah (Dune Chronicles Book 2)", some("Dune Chronicles", Some(2.0), Some("Dune Messiah"))),
            ("The Fifth Season (The Broken Earth, #1)", some("The Broken Earth", Some(1.0), Some("The Fifth Season"))),
            ("Side Story (Rivers of London, #2.5)", some("Rivers of London", Some(2.5), Some("Side Story"))),
            ("Der Titel (Die Reihe, Band 3)", some("Die Reihe", Some(3.0), Some("Der Titel"))),
            ("Le Titre (La Série, Tome 3)", some("La Série", Some(3.0), Some("Le Titre"))),
            ("Titel [Reihe 3]", some("Reihe", Some(3.0), Some("Titel"))),
            ("Titel（Reihe 第３巻）", some("Reihe", Some(3.0), Some("Titel"))),
            ("Titel (Reihe 3)", some("Reihe", Some(3.0), Some("Titel"))),
                        ("Children of Dune (Dune Chronicles)", some("Dune Chronicles", None, Some("Children of Dune"))),
            ("Chapterhouse: A Dune Chronicles Novel", some("Dune Chronicles", None, Some("Chapterhouse"))),
            ("One Piece Vol. 100", some("One Piece", Some(100.0), None)),
            ("ワンピース第３巻", some("ワンピース", Some(3.0), None)),
            ("Batman #300", some("Batman", Some(300.0), None)),
            ("My Life — Volume 1", some("My Life", Some(1.0), None)),
            ("Name Band 3", some("Name", Some(3.0), None)),
        ] {
            assert_eq!(parsed(title, &shelf), want, "{title}");
        }
        for plain in [
            "Title: Roman",
            "Title (German Edition)",
            "Emma (Penguin Classics)",
            "Fahrenheit 451",
            "Catch-22",
            "1984",
            "2001: A Space Odyssey",
            "The 7 Habits of Highly Effective People: Powerful Lessons",
            "Title (Book 1)",
            "Title (Part 2)",
            "Title (Volume 2 of 3)",
            "Title (X, #1-3)",
            "Books 1-3 Box Set",
            "Title (The Complete Trilogy)",
            "Title (Dune Chronicles, #1-3)",
            "Dune: Complete Dune Chronicles Collection",
        ] {
            assert_eq!(parsed(plain, &shelf), None, "{plain}");
        }
    }

    /// What the series-in-title card says for `title` on a shelf of `extra`.
    fn read(title: &str, extra: &[Book]) -> Option<(String, Option<f64>, Option<String>)> {
        let mut books = vec![
            book(1, "Dune", &["Frank Herbert"], Some("Dune Chronicles")),
            book(2, "Emma", &["Jane Austen"], Some("Penguin Classics")),
        ];
        books.extend_from_slice(extra);
        books.push(book(99, title, &["Frank Herbert"], None));
        let card = of(ReviewKind::SeriesInTitle, &books)
            .into_iter()
            .find(|c| c.items.iter().any(|i| i.book_id == 99))?;
        let item = card.items.iter().find(|i| i.book_id == 99)?;
        Some((card.options.last()?.clone(), item.new_index, item.new_title.clone()))
    }

    #[test]
    fn regression_corpus_of_real_world_titles() {
        let some = |name: &str, index: f64, title: Option<&str>| {
            Some((name.to_string(), Some(index), title.map(str::to_string)))
        };
        for (title, want) in [
            ("The Fifth Season (The Broken Earth, #1)", some("The Broken Earth", 1.0, Some("The Fifth Season"))),
            ("Words of Radiance (The Stormlight Archive #2)", some("The Stormlight Archive", 2.0, Some("Words of Radiance"))),
            ("Guards! Guards! (Discworld, #8; City Watch, #1)", some("Discworld", 8.0, Some("Guards! Guards!"))),
            ("The Colour of Magic (Discworld Novel 1)", some("Discworld", 1.0, Some("The Colour of Magic"))),
            ("Dune Messiah (Dune Chronicles Book 2)", some("Dune Chronicles", 2.0, Some("Dune Messiah"))),
            ("A Court of Thorns and Roses (A Court of Thorns and Roses, 1)",
                some("A Court of Thorns and Roses", 1.0, Some("A Court of Thorns and Roses"))),
            ("Killing Floor (Jack Reacher, Book 1)", some("Jack Reacher", 1.0, Some("Killing Floor"))),
            ("Anne of Green Gables (Anne of Green Gables, No. 1)",
                some("Anne of Green Gables", 1.0, Some("Anne of Green Gables"))),
            ("Culture 03 - Look to Windward", some("Culture", 3.0, Some("Look to Windward"))),
            ("Terry Pratchett - Discworld 02 - The Light Fantastic", some("Discworld", 2.0, Some("The Light Fantastic"))),
            ("Nancy Drew 01: The Secret of the Old Clock", some("Nancy Drew", 1.0, Some("The Secret of the Old Clock"))),
            ("Sandman Vol. 1: Preludes & Nocturnes", some("Sandman", 1.0, Some("Preludes & Nocturnes"))),
            ("One Piece, Vol. 1: Romance Dawn", some("One Piece", 1.0, Some("Romance Dawn"))),
            ("The Art of Computer Programming, Volume 1: Fundamental Algorithms",
                some("The Art of Computer Programming", 1.0, Some("Fundamental Algorithms"))),
            ("Perry Rhodan Neo Band 1: Sternenstaub", some("Perry Rhodan Neo", 1.0, Some("Sternenstaub"))),
            ("Der Herr der Ringe. Bd. 1 - Die Gefährten", some("Der Herr der Ringe", 1.0, Some("Die Gefährten"))),
            ("À la recherche du temps perdu, tome 1 : Du côté de chez Swann",
                some("À la recherche du temps perdu", 1.0, Some("Du côté de chez Swann"))),
            ("Astérix - Tome 1 - Astérix le Gaulois", some("Astérix", 1.0, Some("Astérix le Gaulois"))),
            ("La Passe-miroir (Livre 1) - Les Fiancés de l'hiver", some("La Passe-miroir", 1.0, Some("Les Fiancés de l'hiver"))),
            ("Chainsaw Man, Vol. 1 (1)", some("Chainsaw Man", 1.0, None)),
            ("Saga, Volume 2", some("Saga", 2.0, None)),
            ("Attack on Titan Vol. 1", some("Attack on Titan", 1.0, None)),
            ("Naruto, Vol. 01", some("Naruto", 1.0, None)),
            ("Feynman Lectures on Physics Vol 2", some("Feynman Lectures on Physics", 2.0, None)),
            ("ワンピース第３巻", some("ワンピース", 3.0, None)),
            ("Name Band 3", some("Name", 3.0, None)),
            ("Chapterhouse: A Dune Chronicles Novel", Some(("Dune Chronicles".into(), None, Some("Chapterhouse".into())))),
        ] {
            assert_eq!(read(title, &[]), want, "{title}");
        }
        for plain in [
            "Apollo 13: The Untold Story",
            "Area 51: An Uncensored History",
            "Windows 11: The Missing Manual",
            "Python 3 - Das umfassende Handbuch",
            "Psalm 23: A Commentary",
            "World War 2: A History",
            "Matthew 5: The Sermon on the Mount",
            "Mission 66 - A History",
            "Codename 47: Hitman",
            "Rule #1",
            "Rule #1: The Simple Strategy for Successful Investing",
            "Tao Te Ching (Shambhala Pocket Library 12)",
            "Beowulf (Norton Critical Edition 3)",
            "Hamlet (Folger Shakespeare Library)",
            "Meditations (Penguin Classics)",
            "Tschick (German Edition)",
            "Fahrenheit 451",
            "1984",
            "2001: A Space Odyssey",
            "Catch-22",
            "The 4-Hour Workweek",
            "12 Rules for Life: An Antidote to Chaos",
            "Project Hail Mary: A Novel",
            "The Expanse Box Set: Books 1-3",
            "Harry Potter: The Complete Collection (1-7)",
            "Fullmetal Alchemist, Vol. 1-3 (3-in-1 Edition)",
            "Book 1 - Intro",
            "Volume 3: Return",
            "Title (Part 2)",
            "Foundation Trilogy (Foundation 1-3)",
        ] {
            assert_eq!(read(plain, &[]), None, "{plain}");
        }
    }

    #[test]
    fn a_bare_number_in_a_title_needs_company() {
        let shelf = [book(5, "Hyperion", &["Dan Simmons"], Some("Hyperion"))];
        let more = [book(5, "Apollo 11: One Giant Leap", &["Frank Herbert"], None)];
        // The series is in the library.
        assert_eq!(read("Hyperion 2: The Fall of Hyperion", &shelf).map(|r| r.1), Some(Some(2.0)));
        // A second book parses to the same series.
        assert!(read("Apollo 13: The Untold Story", &more).is_some());
        // A zero-padded number is a series number by itself.
        assert!(read("Apollo 01 - The Untold Story", &[]).is_some());
        // As is a `#` once another book backs it.
        let rules = [book(5, "Goosebumps #2: Monster Blood", &["Frank Herbert"], None)];
        assert_eq!(read("Goosebumps #1: Welcome to Dead House", &rules).map(|r| r.0), Some("Goosebumps".into()));
        assert_eq!(read("Goosebumps #1: Welcome to Dead House", &[]), None);
    }

    #[test]
    fn leaves_a_book_alone_once_its_series_and_number_are_set() {
        let mut done = book(1, "One Piece Vol. 1", &["Oda"], Some("One Piece"));
        done.series_index = Some(1.0);
        let todo = book(2, "One Piece Vol. 2", &["Oda"], Some("One Piece"));
        let found = of(ReviewKind::SeriesInTitle, &[done, todo]);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].items.len(), 1);
        assert_eq!(found[0].items[0].book_id, 2);
        assert_eq!(found[0].items[0].new_title, None);
        assert_eq!(found[0].items[0].new_index, Some(2.0));
    }

    #[test]
    fn flags_series_that_are_not_series() {
        let mut penguin = book(7, "Emma", &["Jane Austen"], Some("Penguin"));
        penguin.publisher = Some("Penguin".into());
        // One book with a wrong publisher doesn't make its series junk.
        let mut culture = book(13, "Look to Windward", &["Iain Banks"], Some("Culture"));
        culture.publisher = Some("Culture".into());
        let books = [
            book(1, "Dune", &["Frank Herbert"], Some("NOVEL")),
            book(2, "Emma", &["Jane Austen"], Some("Novels")),
            book(3, "Hyperion", &["Dan Simmons"], Some("SF-Masterworks")),
            book(4, "Walden", &["Henry Thoreau"], Some("Penguin Classics")),
            penguin,
            book(8, "Rivers of London", &["Ben Aaronovitch"], Some("Rivers of London")),
            book(9, "Foundation", &["Isaac Asimov"], Some("Foundation")),
            book(10, "Star Wars", &["A"], Some("Star Wars")),
            book(11, "Star Wars 2", &["B"], Some("Star Wars")),
            culture,
            book(14, "Excession", &["Iain Banks"], Some("Culture")),
            book(12, "Dune 2", &["Frank Herbert"], Some("The Novel Experiment")),
        ];
        let found = of(ReviewKind::SeriesJunk, &books);
        let keys: Vec<_> = found.iter().map(|s| s.key.as_str()).collect();
        assert_eq!(keys, ["junk:novel", "junk:novels", "junk:penguin", "junk:penguinclassics", "junk:sfmasterworks"]);
        assert_eq!(found[0].items.len(), 1);
        assert_eq!(found[0].options, ["NOVEL"]);
    }

    fn online(book_id: i64, series: &[(&str, &[&str], Option<f64>)]) -> OnlineSeries {
        OnlineSeries {
            book_id,
            standalone: false,
            series: series
                .iter()
                .map(|(qid, names, index)| OnlineSeriesItem {
                    qid: qid.to_string(),
                    names: names.iter().map(|n| n.to_string()).collect(),
                    preferred: names.iter().take(2).map(|n| n.to_string()).collect(),
                    index: *index,
                })
                .collect(),
        }
    }

    #[test]
    fn groups_found_series_and_offers_the_library_spelling_first() {
        let books = [
            book(1, "Rivers of London", &["Ben Aaronovitch"], Some("The Rivers of London")),
            book(2, "Moon Over Soho", &["Ben Aaronovitch"], None),
            book(3, "Broken Homes", &["Ben Aaronovitch"], Some("NOVEL")),
            book(4, "Guards! Guards!", &["Terry Pratchett"], None),
        ];
        let rivers = ("Q1", &["Rivers of London", "Die Flüsse von London"][..]);
        let found = suggest_with(
            &books,
            &[
                online(2, &[(rivers.0, rivers.1, Some(2.0))]),
                online(3, &[(rivers.0, rivers.1, Some(4.0))]),
                // Several series: the one with a number wins over the first.
                online(4, &[("Q9", &["City Watch"], None), ("Q8", &["Discworld"], Some(8.0))]),
            ],
            &[],
        );
        let found: Vec<_> = found.iter().filter(|s| s.kind == ReviewKind::SeriesFound).collect();
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].key, "found:Q1");
        assert_eq!(found[0].options, ["The Rivers of London", "Rivers of London", "Die Flüsse von London"]);
        let ids: Vec<_> = found[0].items.iter().map(|i| (i.book_id, i.new_index)).collect();
        assert_eq!(ids, [(2, Some(2.0)), (3, Some(4.0))]);
        assert_eq!(found[1].key, "found:Q8");
    }

    #[test]
    fn a_series_found_online_never_replaces_or_duplicates() {
        let mut numbered = book(1, "Moon Over Soho", &["Ben Aaronovitch"], Some("Rivers of London"));
        numbered.series_index = Some(2.0);
        let books = [
            numbered,
            book(2, "Broken Homes", &["Ben Aaronovitch"], Some("Rivers of London")),
            book(3, "Whispers Underground", &["Ben Aaronovitch"], Some("Peter Grant")),
            book(4, "Culture 01 - Consider Phlebas", &["Iain Banks"], None),
        ];
        let rivers = &["Rivers of London"][..];
        let found = suggest_with(
            &books,
            &[
                online(1, &[("Q1", rivers, Some(2.0))]),
                online(2, &[("Q1", rivers, Some(4.0))]),
                online(3, &[("Q1", rivers, Some(3.0))]),
                online(4, &[("Q5", &["Culture"], Some(1.0))]),
            ],
            &[],
        );
        // Book 2 only gains a number; 1 has one, 3 is in another series. The
        // lookup claims book 4 before its title does.
        let cards: Vec<_> = found.iter().map(|s| (s.kind, s.items.iter().map(|i| i.book_id).collect::<Vec<_>>())).collect();
        assert_eq!(cards, [(ReviewKind::SeriesFound, vec![2]), (ReviewKind::SeriesFound, vec![4])]);
        assert_eq!(found[0].items[0].current, "Rivers of London");
        assert_eq!(found[1].items[0].current, "");
    }

    #[test]
    fn a_title_suffix_must_be_the_series_and_its_dressing() {
        let library = [book(9, "Thrawn", &["Frank Herbert"], Some("Thrawn"))];
        assert_eq!(parsed("Star Wars: Thrawn", &library), None);
        assert!(parsed("Foo: The Brand New Thrawn Novella", &library).is_some());
        let rivers = [book(9, "Rivers of London", &["Frank Herbert"], Some("Rivers of London"))];
        assert!(parsed("Winter's Gifts: The Brand New Rivers Of London Novella", &rivers).is_some());
        let diaries = [book(9, "All Systems Red", &["Frank Herbert"], Some("The Murderbot Diaries"))];
        assert!(parsed("Artificial Condition--The Murderbot Diaries", &diaries).is_some());
    }

    #[test]
    fn a_kept_title_is_skipped_for_a_book_with_another_series_and_number() {
        let mut b = book(1, "Saga Vol. 1", &["Brian K. Vaughan"], Some("Other"));
        b.series_index = Some(3.0);
        assert!(of(ReviewKind::SeriesInTitle, &[b]).is_empty());
    }

    #[test]
    fn a_found_series_without_preferred_names_still_offers_one() {
        let books = [book(1, "Moon Over Soho", &["Ben Aaronovitch"], None)];
        let mut o = online(1, &[("Q1", &["Rivers of London"], Some(2.0))]);
        o.series[0].preferred.clear();
        let found = suggest_with(&books, &[o], &[]);
        assert_eq!(found[0].options, ["Rivers of London"]);
    }

    #[test]
    fn a_skipped_card_no_longer_claims_its_books() {
        let books = [book(1, "Culture 01 - Consider Phlebas", &["Iain Banks"], None)];
        let o = [online(1, &[("Q5", &["Culture"], Some(1.0))])];
        let kinds = |skipped: &[String]| -> Vec<ReviewKind> {
            suggest_with(&books, &o, skipped).iter().map(|s| s.kind).collect()
        };
        assert_eq!(kinds(&[]), [ReviewKind::SeriesFound]);
        assert_eq!(kinds(&["found:Q5".into()]), [ReviewKind::SeriesFound, ReviewKind::SeriesInTitle]);
        assert_eq!(kinds(&["found:Q5#1".into()]), [ReviewKind::SeriesFound, ReviewKind::SeriesInTitle]);
    }

    #[test]
    fn matches_authors_across_spellings() {
        assert!(same_person("Iain M. Banks".into(), "Iain Banks".into()));
        assert!(same_person("Ben Aaronovitch".into(), "Ben Aaronovich".into()));
        assert!(!same_person("Terry Pratchett".into(), "Isaac Asimov".into()));
        assert!(!same_person("".into(), "".into()));
    }

    fn siblings(books: &[Book], online: &[OnlineSeries]) -> Vec<ReviewSuggestion> {
        suggest_with(books, online, &[]).into_iter().filter(|s| s.kind == ReviewKind::SeriesSibling).collect()
    }

    fn many(author: &str, series: Option<&str>, from: i64, n: i64) -> Vec<Book> {
        (from..from + n).map(|id| book(id, &format!("Title {id}"), &[author], series)).collect()
    }

    #[test]
    fn suggests_the_series_for_the_rest_of_an_authors_books() {
        let mut books = many("Ben Aaronovitch", Some("Rivers of London"), 1, 2);
        books.extend(many("Ben Aaronovitch", None, 10, 6));
        books.extend(many("Terry Pratchett", None, 20, 3));
        let cards = siblings(&books, &[]);
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].key, "sibling:benaaronovitch");
        assert_eq!(cards[0].options, ["Rivers of London"]);
        assert_eq!(cards[0].items.len(), 6);
        assert!(cards[0].items.iter().all(|i| i.new_index.is_none() && i.current.is_empty()));
    }

    #[test]
    fn leaves_prolific_authors_with_many_loose_books_alone() {
        let mut books = many("Stephen King", Some("Dark Tower"), 1, 7);
        books.extend(many("Stephen King", None, 10, 50));
        assert!(siblings(&books, &[]).is_empty());
        // Known standalones count on neither side, so what is left qualifies.
        let standalone: Vec<_> = (10..50)
            .map(|book_id| OnlineSeries { book_id, standalone: true, series: Vec::new() })
            .collect();
        let cards = siblings(&books, &standalone);
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].items.len(), 10);
    }

    #[test]
    fn books_in_other_cards_are_not_counted_or_suggested() {
        let mut books = many("Ben Aaronovitch", Some("Rivers of London"), 1, 2);
        books.extend(many("Ben Aaronovitch", None, 10, 4));
        books.push(book(20, "Rivers 05 - Foxglove Summer", &["Ben Aaronovitch"], None));
        let found = [online(10, &[("Q1", &["Rivers of London"], Some(2.0))])];
        let cards = siblings(&books, &found);
        let ids: Vec<_> = cards[0].items.iter().map(|i| i.book_id).collect();
        assert_eq!(ids, [11, 12, 13]);
        // Without the claimed books the ratio fails: 2 series vs 13 loose.
        let mut books = many("Ben Aaronovitch", Some("Rivers of London"), 1, 2);
        books.extend(many("Ben Aaronovitch", None, 10, 3));
        books.extend(many("Ben Aaronovitch", None, 30, 10));
        let claimed: Vec<_> = (30..40).map(|id| online(id, &[("Q1", &["Rivers of London"], None)])).collect();
        assert_eq!(siblings(&books, &claimed).len(), 1);
        assert!(siblings(&books, &[]).is_empty());
    }

    #[test]
    fn only_the_first_author_counts_and_junk_is_no_evidence() {
        let mut books = vec![
            book(1, "A", &["Ben Aaronovitch"], None),
            book(2, "B", &["Someone Else", "Ben Aaronovitch"], Some("Rivers of London")),
            book(3, "C", &["Ben Aaronovitch"], Some("NOVEL")),
            book(4, "D", &["Ben Aaronovitch"], Some("Novels")),
        ];
        assert!(siblings(&books, &[]).is_empty());
        // The junk-series books are themselves candidates once there is evidence.
        books.push(book(5, "E", &["Ben Aaronovitch"], Some("Rivers of London")));
        assert!(siblings(&books, &[]).is_empty(), "one series book is too little");
        books.push(book(6, "F", &["Ben Aaronovitch"], Some("Rivers of London")));
        let ids: Vec<_> = siblings(&books, &[])[0].items.iter().map(|i| i.book_id).collect();
        assert_eq!(ids, [1, 3, 4]);
    }

    #[test]
    fn offers_every_series_of_the_author_most_used_first() {
        let mut books = many("Terry Pratchett", Some("Discworld"), 1, 3);
        books.extend(many("Terry Pratchett", Some("Johnny Maxwell"), 10, 1));
        books.extend(many("Terry Pratchett", Some("Discworld"), 20, 0));
        books.extend(many("Terry Pratchett", Some("Long Earth"), 30, 2));
        books.extend(many("Terry Pratchett", None, 40, 2));
        let cards = siblings(&books, &[]);
        assert_eq!(cards[0].options, ["Discworld", "Long Earth", "Johnny Maxwell"]);
    }

    #[test]
    fn lists_books_without_identity_or_cover_once() {
        let mut bare = book(7, "9780141395852", &["Unknown"], None);
        bare.cover_path = None;
        let mut coverless = book(3, "Anathem", &["Neal Stephenson"], None);
        coverless.cover_path = None;
        let found = suggest(&[bare, coverless, book(1, "Dune", &["Frank Herbert"], None)]);
        let keys: Vec<_> = found.iter().map(|s| s.key.as_str()).collect();
        assert_eq!(keys, ["missing:identity:7", "missing:cover:3"]);
    }
}
