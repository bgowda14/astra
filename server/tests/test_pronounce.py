from astra_core.pronounce import NAMES, Lexicon, normalize, words_in


def test_numbers_and_times_become_words():
    assert normalize("It's 1:45 AM.") == "It's one forty-five AM.".replace("-", " ")
    assert normalize("Meet at 7:05 pm") == "Meet at seven oh five PM"
    assert normalize("About 238,900 miles") == "About two hundred and thirty eight thousand, nine hundred miles"
    assert normalize("Save 20% on the 3rd") == "Save twenty percent on the third"
    assert normalize("$1,000 prize") == "one thousand dollars prize"
    assert normalize("real-time") == "real time"


def test_words_in():
    assert words_in("Hi, Kath's FastAPI app!") == ["hi", "kath's", "fastapi", "app"]


def test_names_and_new_words_get_pronunciations(tmp_path, monkeypatch):
    monkeypatch.setitem(NAMES, "kath", "k ˈ æ θ")
    main = tmp_path / "main.txt"
    main.write_text("hi h ˈ I\n")
    tokens = tmp_path / "tokens.txt"
    tokens.write_text("\n".join(f"{c} {i}" for i, c in enumerate("ˈˌæstɹəbʌθpuʤɡWdzhIkmn")))
    lex = Lexicon(main, tmp_path / "astra.txt", tokens)
    assert lex.unknown("Hi Kath and Sam") == ["and", "kath", "sam"]
    lex._ipa = lambda word: "ænd"            # stand-in for espeak
    added = lex.learn(["kath", "kath's", "sam", "and"])
    assert added == ["kath", "kath's", "sam", "and"]
    custom = (tmp_path / "astra.txt").read_text()
    assert f"kath {NAMES['kath']}\n" in custom
    assert "kath's k ˈ æ θ s\n" in custom      # possessive after a voiceless sound
    assert lex.unknown("Kath and Sam") == []
    again = Lexicon(main, tmp_path / "astra.txt", tokens)   # remembered across restarts
    assert again.unknown("sam") == []
