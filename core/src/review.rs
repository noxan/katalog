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
    /// Series and number stuck in the title ("Hyperion 01 - Hyperion").
    SeriesInTitle,
    /// A series value that is not a series ("Novel", "SF Masterworks", the
    /// publisher). Applying clears series and number.
    SeriesJunk,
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
    /// `SeriesInTitle`: the title without its series prefix, and the number.
    pub new_title: Option<String>,
    pub new_index: Option<f64>,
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
    let mut out = author_spellings(books);
    out.extend(author_splits(books));
    out.extend(series_names(books));
    out.extend(series_in_titles(books));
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

/// Split "Hyperion 01 - Hyperion", "Hyperion 2: The Fall of Hyperion" or
/// "Author - Series 01 - Title" into (series, number, title).
fn split_series_title(title: &str) -> Option<(String, f64, String)> {
    let mut seps: Vec<(usize, &str)> =
        [" - ", ": "].iter().flat_map(|sep| title.match_indices(sep)).collect();
    seps.sort();
    seps.into_iter().find_map(|(at, sep)| {
        let rest = title[at + sep.len()..].trim();
        let (name, number) = title[..at].trim_end().rsplit_once(char::is_whitespace)?;
        let number = number.trim_start_matches('#');
        // Two digits at most: "Fahrenheit 451: …" is not book 451 of a series.
        if rest.is_empty() || number.is_empty() || number.len() > 2 {
            return None;
        }
        let index: u32 = number.parse().ok()?;
        // Drop a leading "Author - ".
        let name = name.rsplit(" - ").next().unwrap_or(name).trim();
        (!name.is_empty()).then(|| (name.to_string(), f64::from(index), rest.to_string()))
    })
}

fn series_in_titles(books: &[Book]) -> Vec<ReviewSuggestion> {
    let library = series_by_key(books);
    let mut groups: BTreeMap<String, (String, Vec<ReviewItem>, Vec<&Book>)> = BTreeMap::new();
    for book in books {
        let Some((name, index, rest)) = split_series_title(&book.title) else { continue };
        let key = series_key(&name);
        if key.is_empty() {
            continue;
        }
        let entry = groups.entry(key).or_insert((name, Vec::new(), Vec::new()));
        entry.1.push(ReviewItem {
            new_title: Some(rest),
            new_index: Some(index),
            ..item(book, &book.title)
        });
        entry.2.push(book);
    }
    groups
        .into_iter()
        .map(|(key, (parsed, mut items, books))| {
            // Offer the series these books already carry first, then other
            // spellings in the library, then the name found in the title.
            let mut own: BTreeMap<&str, usize> = BTreeMap::new();
            for series in books.iter().filter_map(|b| b.series.as_deref()).map(str::trim) {
                if !series.is_empty() {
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

/// Whole values that name a kind of book, not a series.
const JUNK_SERIES: [&str; 21] = [
    "novel", "novels", "a novel", "fiction", "book", "books", "ebook", "roman", "romane",
    "roman policier", "novela", "stories", "short stories", "collection", "series",
    "standalone", "stand alone", "unknown", "none", "na", "untitled",
];

/// Words that name an imprint's line, not a story ("SF Masterworks", "Penguin Classics").
const IMPRINT_WORDS: [&str; 7] =
    ["masterworks", "classics", "press", "publishing", "verlag", "editions", "imprint"];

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
            split_series_title("Culture #06 - Look to Windward"),
            Some(("Culture".into(), 6.0, "Look to Windward".into()))
        );
        assert_eq!(
            split_series_title("Jemisin, N. K. - The Broken Earth 01 - The Fifth Season"),
            Some(("The Broken Earth".into(), 1.0, "The Fifth Season".into()))
        );
        for plain in [
            "The 4-Hour Workweek: Escape 9–5, Live Anywhere - Expanded and Updated",
            "Fahrenheit 451: A Novel",
            "2001: A Space Odyssey",
            "Atomic Habits: Tiny Changes, Remarkable Results",
        ] {
            assert_eq!(split_series_title(plain), None, "{plain}");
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
