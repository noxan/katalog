import Foundation

// Trimmed real answers of the Wikidata action API (languages en, de, fr only).

let wikidataSearchGuards = #"""
{
 "batchcomplete": "",
 "query": {
  "searchinfo": {
   "totalhits": 2
  },
  "search": [
   {
    "ns": 0,
    "title": "Q2078564",
    "pageid": 2005623
   },
   {
    "ns": 0,
    "title": "Q116787414",
    "pageid": 111557761
   }
  ]
 }
}
"""#
let wikidataWorks = #"""
{
 "entities": {
  "Q6907535": {
   "id": "Q6907535",
   "labels": {
    "en": {
     "language": "en",
     "value": "Moon Over Soho"
    },
    "fr": {
     "language": "fr",
     "value": "Magie noire à Soho"
    },
    "de": {
     "language": "de",
     "value": "Schwarzer Mond über Soho"
    }
   },
   "aliases": {},
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 816409,
         "id": "Q816409"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 30609751,
         "id": "Q30609751"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "7241753c62a310cf84895620ea82250dcea65835",
         "datavalue": {
          "value": "2",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  },
  "Q2078564": {
   "id": "Q2078564",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Au guet !"
    },
    "en": {
     "language": "en",
     "value": "Guards! Guards!"
    },
    "de": {
     "language": "de",
     "value": "Wachen! Wachen!"
    }
   },
   "aliases": {},
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 46248,
         "id": "Q46248"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 3257270,
         "id": "Q3257270"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "94d4f77373c2051829a238495246b458b7737ef9",
         "datavalue": {
          "value": "8",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     },
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 122929150,
         "id": "Q122929150"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "2a1ced1dca90648ea7e306acbadd74fc81a10722",
         "datavalue": {
          "value": "1",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  },
  "Q116787414": {
   "id": "Q116787414",
   "labels": {
    "en": {
     "language": "en",
     "value": "Ep 407 - Guards! Guards! by Terry Pratchett"
    }
   },
   "aliases": {},
   "claims": {
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 110568144,
         "id": "Q110568144"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ]
   }
  },
  "Q2652386": {
   "id": "Q2652386",
   "labels": {
    "en": {
     "language": "en",
     "value": "Blood of Elves"
    },
    "fr": {
     "language": "fr",
     "value": "Le Sang des elfes"
    },
    "de": {
     "language": "de",
     "value": "Das Erbe der Elfen"
    }
   },
   "aliases": {},
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 312101,
         "id": "Q312101"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 11835640,
         "id": "Q11835640"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "0e979f28bf306fefdcd352b4eb8dee5da2153a6d",
         "datavalue": {
          "value": "3",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  }
 },
 "success": 1
}
"""#
let wikidataAuthors = #"""
{
 "entities": {
  "Q816409": {
   "id": "Q816409",
   "labels": {
    "de": {
     "language": "de",
     "value": "Ben Aaronovitch"
    },
    "en": {
     "language": "en",
     "value": "Ben Aaronovitch"
    },
    "fr": {
     "language": "fr",
     "value": "Ben Aaronovitch"
    }
   },
   "aliases": {
    "de": [
     {
      "language": "de",
      "value": "Ben Dylan Aaronovitch"
     }
    ]
   }
  },
  "Q46248": {
   "id": "Q46248",
   "labels": {
    "de": {
     "language": "de",
     "value": "Terry Pratchett"
    },
    "en": {
     "language": "en",
     "value": "Terry Pratchett"
    },
    "fr": {
     "language": "fr",
     "value": "Terry Pratchett"
    }
   },
   "aliases": {
    "fr": [
     {
      "language": "fr",
      "value": "Pterry"
     },
     {
      "language": "fr",
      "value": "Pterry Pratchett"
     }
    ],
    "de": [
     {
      "language": "de",
      "value": "Terence David John PRATCHETT"
     },
     {
      "language": "de",
      "value": "Sir Terence David John PRATCHETT"
     },
     {
      "language": "de",
      "value": "Sir Terry PRATCHETT"
     }
    ],
    "en": [
     {
      "language": "en",
      "value": "Terence David John \"Terry\" Pratchett"
     },
     {
      "language": "en",
      "value": "Sir Terry Pratchett"
     }
    ]
   }
  },
  "Q312101": {
   "id": "Q312101",
   "labels": {
    "de": {
     "language": "de",
     "value": "Andrzej Sapkowski"
    },
    "en": {
     "language": "en",
     "value": "Andrzej Sapkowski"
    },
    "fr": {
     "language": "fr",
     "value": "Andrzej Sapkowski"
    }
   },
   "aliases": {}
  }
 },
 "success": 1
}
"""#
let wikidataSeries = #"""
{
 "entities": {
  "Q30609751": {
   "id": "Q30609751",
   "labels": {
    "en": {
     "language": "en",
     "value": "Rivers of London"
    },
    "de": {
     "language": "de",
     "value": "Die-Flüsse-von-London-Reihe"
    },
    "fr": {
     "language": "fr",
     "value": "Le Dernier Apprenti Sorcier"
    }
   },
   "aliases": {
    "fr": [
     {
      "language": "fr",
      "value": "Le Dernier Apprenti Sorcier (série)"
     }
    ],
    "en": [
     {
      "language": "en",
      "value": "PC Grant series"
     },
     {
      "language": "en",
      "value": "Peter Grant"
     }
    ],
    "de": [
     {
      "language": "de",
      "value": "Rivers of London"
     }
    ]
   }
  },
  "Q3257270": {
   "id": "Q3257270",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Livres du Disque-monde"
    },
    "en": {
     "language": "en",
     "value": "Discworld"
    },
    "de": {
     "language": "de",
     "value": "Scheibenwelt-Romane"
    }
   },
   "aliases": {
    "fr": [
     {
      "language": "fr",
      "value": "Annales du Disque-monde"
     },
     {
      "language": "fr",
      "value": "Annales du Disque-Monde"
     },
     {
      "language": "fr",
      "value": "Livres du Disque-Monde"
     },
     {
      "language": "fr",
      "value": "Les Annales du Disque-monde"
     },
     {
      "language": "fr",
      "value": "Les romans du Disque-monde"
     },
     {
      "language": "fr",
      "value": "romandes du Disque-monde"
     }
    ]
   }
  },
  "Q122929150": {
   "id": "Q122929150",
   "labels": {
    "en": {
     "language": "en",
     "value": "Ankh-Morpork City Watch series"
    }
   },
   "aliases": {
    "en": [
     {
      "language": "en",
      "value": "Discworld - Ankh-Morpork City Watch"
     },
     {
      "language": "en",
      "value": "City Watch series"
     }
    ]
   }
  },
  "Q11835640": {
   "id": "Q11835640",
   "labels": {
    "en": {
     "language": "en",
     "value": "The Witcher"
    },
    "de": {
     "language": "de",
     "value": "Geralt-Saga"
    },
    "fr": {
     "language": "fr",
     "value": "Le Sorceleur"
    }
   },
   "aliases": {
    "en": [
     {
      "language": "en",
      "value": "The Witcher saga"
     }
    ],
    "de": [
     {
      "language": "de",
      "value": "Hexer-Saga"
     },
     {
      "language": "de",
      "value": "The Witcher"
     }
    ]
   }
  }
 },
 "success": 1
}
"""#
let wikidataFoundationWorks = #"""
{
 "entities": {
  "Q1564644": {
   "id": "Q1564644",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Cycle de Fondation"
    },
    "en": {
     "language": "en",
     "value": "Foundation series"
    },
    "de": {
     "language": "de",
     "value": "Foundation-Zyklus"
    }
   },
   "aliases": {
    "en": [
     {
      "language": "en",
      "value": "The Foundation Series"
     }
    ]
   },
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 34981,
         "id": "Q34981"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ]
   }
  },
  "Q753894": {
   "id": "Q753894",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Fondation"
    },
    "en": {
     "language": "en",
     "value": "Foundation"
    },
    "de": {
     "language": "de",
     "value": "Der Tausendjahresplan"
    }
   },
   "aliases": {},
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 34981,
         "id": "Q34981"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 1564644,
         "id": "Q1564644"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "0e979f28bf306fefdcd352b4eb8dee5da2153a6d",
         "datavalue": {
          "value": "3",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     },
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 20899148,
         "id": "Q20899148"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "2a1ced1dca90648ea7e306acbadd74fc81a10722",
         "datavalue": {
          "value": "1",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  },
  "Q839800": {
   "id": "Q839800",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Fondation et Empire"
    },
    "en": {
     "language": "en",
     "value": "Foundation and Empire"
    },
    "de": {
     "language": "de",
     "value": "Der galaktische General"
    }
   },
   "aliases": {
    "en": [
     {
      "language": "en",
      "value": "The Man Who Upset the Universe"
     }
    ]
   },
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 34981,
         "id": "Q34981"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 1564644,
         "id": "Q1564644"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "cbff8d4b3b7b35f905ef3147a7a6cb88845a774f",
         "datavalue": {
          "value": "4",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     },
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 20899148,
         "id": "Q20899148"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "7241753c62a310cf84895620ea82250dcea65835",
         "datavalue": {
          "value": "2",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  },
  "Q938629": {
   "id": "Q938629",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "L'Aube de Fondation"
    },
    "en": {
     "language": "en",
     "value": "Forward the Foundation"
    },
    "de": {
     "language": "de",
     "value": "Das Foundation-Projekt"
    }
   },
   "aliases": {},
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 34981,
         "id": "Q34981"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 1564644,
         "id": "Q1564644"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "7241753c62a310cf84895620ea82250dcea65835",
         "datavalue": {
          "value": "2",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  },
  "Q783533": {
   "id": "Q783533",
   "labels": {
    "fr": {
     "language": "fr",
     "value": "Prélude à Fondation"
    },
    "en": {
     "language": "en",
     "value": "Prelude to Foundation"
    },
    "de": {
     "language": "de",
     "value": "Die Rettung des Imperiums"
    }
   },
   "aliases": {
    "fr": [
     {
      "language": "fr",
      "value": "Prélude à fondation"
     },
     {
      "language": "fr",
      "value": "Prelude a Fondation"
     },
     {
      "language": "fr",
      "value": "Université de Streeling"
     }
    ],
    "de": [
     {
      "language": "de",
      "value": "Prelude to Foundation"
     }
    ]
   },
   "claims": {
    "P50": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P50",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 34981,
         "id": "Q34981"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement"
     }
    ],
    "P179": [
     {
      "mainsnak": {
       "snaktype": "value",
       "property": "P179",
       "datavalue": {
        "value": {
         "entity-type": "item",
         "numeric-id": 1564644,
         "id": "Q1564644"
        },
        "type": "wikibase-entityid"
       },
       "datatype": "wikibase-item"
      },
      "type": "statement",
      "qualifiers": {
       "P1545": [
        {
         "snaktype": "value",
         "property": "P1545",
         "hash": "2a1ced1dca90648ea7e306acbadd74fc81a10722",
         "datavalue": {
          "value": "1",
          "type": "string"
         },
         "datatype": "string"
        }
       ]
      }
     }
    ]
   }
  }
 },
 "success": 1
}
"""#
