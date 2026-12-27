import os
import re
import threading
from itertools import product

import numpy as np

PHONEME_MODEL = os.getenv("PHONEME_MODEL", "facebook/wav2vec2-lv-60-espeak-cv-ft")
SAMPLE_RATE = 16000
PERFECT_FROM = 0.9
MAX_PRONUNCIATIONS = 32
MISTAKE_PENALTY = 35
# Below this a word counts as a different word (e.g. KUCING or DOG for CAT): 0 marks.
WRONG_WORD_BELOW = 30
SHORT_WORD_PHONES = 6
FINAL_STOPS = {"T", "D", "K", "P", "B", "G"}

VOWELS = {"AA", "AE", "AH", "AO", "AW", "AY", "EH", "ER", "EY", "IH", "IY", "OW", "OY", "UH", "UW"}

CLOSE_VOWELS = [
    {"IH", "IY"},
    {"UH", "UW"},
    {"AH", "AA", "AO"},
    {"AH", "ER"},
    {"AH", "IH"},
    {"EH", "AE"},
    {"EH", "EY"},
    {"OW", "AO"},
    # Malaysian English: "kaat" for CAT, "a" for I.
    {"AE", "AA"},
    {"AE", "AH"},
    {"AY", "AA"},
]

VOICING_PAIRS = [
    {"T", "D"},
    {"P", "B"},
    {"K", "G"},
    {"S", "Z"},
    {"F", "V"},
    {"SH", "ZH"},
    {"CH", "JH"},
]

EASY_PAIRS = [{"TH", "DH"}, {"N", "NG"}]

# A tapped R (as in Malay "ribu") or a flapped T/D ("water"): fine for all three.
FLAP = "DX"
FLAP_MATCHES = {"R", "T", "D"}

IPA_TO_ARPA = {
    "tʃ": ["CH"], "dʒ": ["JH"], "t͡ʃ": ["CH"], "d͡ʒ": ["JH"],
    "tɕh": ["CH"], "tsh": ["CH"], "tʃh": ["CH"], "kh": ["K"], "ph": ["P"], "th": ["T"],
    "tɕ": ["CH"], "dʑ": ["JH"], "ts": ["CH"], "dz": ["JH"],
    "ʰ": [], "ː": [], "ˑ": [], "ʲ": [], "ʷ": [], "̃": [], "ˈ": [], "ˌ": [],
    "aɪ": ["AY"], "aʊ": ["AW"], "eɪ": ["EY"], "oʊ": ["OW"], "əʊ": ["OW"], "ɔɪ": ["OY"],
    "iː": ["IY"], "uː": ["UW"], "ɑː": ["AA"], "ɔː": ["AO"], "ɜː": ["ER"],
    "ɪə": ["IH", "AH"], "eə": ["EH", "AH"], "ʊə": ["UH", "AH"],
    "n̩": ["N"], "l̩": ["L"], "m̩": ["M"],
    "i": ["IY"], "u": ["UW"], "ɑ": ["AA"], "ɔ": ["AO"], "æ": ["AE"], "ʌ": ["AH"], "ɐ": ["AH"],
    "ə": ["AH"], "ɛ": ["EH"], "e": ["EH"], "ɜ": ["ER"], "ɝ": ["ER"], "ɚ": ["ER"],
    "ɪ": ["IH"], "ᵻ": ["IH"], "ʊ": ["UH"], "o": ["OW"], "a": ["AA"], "ɒ": ["AA"],
    "p": ["P"], "b": ["B"], "t": ["T"], "d": ["D"], "k": ["K"], "g": ["G"], "ɡ": ["G"],
    "f": ["F"], "v": ["V"], "θ": ["TH"], "ð": ["DH"], "s": ["S"], "z": ["Z"],
    "ʃ": ["SH"], "ʒ": ["ZH"], "h": ["HH"], "m": ["M"], "n": ["N"], "ŋ": ["NG"],
    "l": ["L"], "ɫ": ["L"], "ɹ": ["R"], "r": ["R"], "ɾ": [FLAP], "ɽ": [FLAP], "w": ["W"], "j": ["Y"],
    "x": ["HH"], "ç": ["HH"], "χ": ["HH"], "ʔ": [],
    "ɖ": ["D"], "ʈ": ["T"], "ɳ": ["N"], "ɲ": ["N", "Y"], "ɭ": ["L"], "ʎ": ["L"],
    "ɕ": ["SH"], "ʑ": ["ZH"], "ʂ": ["SH"], "ʐ": ["ZH"], "c": ["K"], "ɟ": ["G"],
    "y": ["UW"], "ʏ": ["UH"], "ø": ["EH"], "œ": ["EH"], "ɯ": ["UW"], "ɤ": ["AH"],
    "ɨ": ["IH"], "ʉ": ["UW"], "ɵ": ["AH"], "ɘ": ["AH"], "ɞ": ["ER"], "ɶ": ["AA"],
    "ʁ": ["GH"], "ɣ": ["GH"], "ʀ": ["GH"], "ɢ": ["G"], "q": ["K"], "β": ["V"], "ʋ": ["V"],
}


FRIENDLY = {
    "TH": "TH", "DH": "TH", "SH": "SH", "ZH": "ZH", "CH": "CH", "JH": "J",
    "NG": "NG", "HH": "H", "Y": "Y", FLAP: "R", "GH": "G",
    # Vowels, as a child would read them.
    "AA": "AH", "AE": "A", "AH": "UH", "AO": "AW", "AW": "OW", "AY": "EYE",
    "EH": "E", "ER": "ER", "EY": "AY", "IH": "I", "IY": "EE", "OW": "OH",
    "OY": "OY", "UH": "U", "UW": "OO",
}

# How to write heard sounds so a child or parent can read them ("ku-ching").
SPELLING = {
    "AA": "a", "AE": "a", "AH": "u", "AO": "o", "AW": "ow", "AY": "ai", "EH": "e",
    "ER": "er", "EY": "ay", "IH": "i", "IY": "ee", "OW": "oh", "OY": "oy", "UH": "u",
    "UW": "oo", "B": "b", "CH": "ch", "D": "d", "DH": "th", "F": "f", "G": "g",
    "GH": "g", "HH": "h", "JH": "j", "K": "k", "L": "l", "M": "m", "N": "n",
    "NG": "ng", "P": "p", "R": "r", "S": "s", "SH": "sh", "T": "t", "TH": "th",
    "V": "v", "W": "w", "Y": "y", "Z": "z", "ZH": "zh", FLAP: "r",
}

_IPA_KEYS = sorted(IPA_TO_ARPA, key=len, reverse=True)

_model = None
_processor = None
_load_error = None
_load_lock = threading.Lock()
_run_lock = threading.Lock()
_cmu = None


def friendly(phone):
    if phone is None:
        return None
    return FRIENDLY.get(phone, phone)


def is_vowel(phone):
    return phone in VOWELS


def _in_pairs(a, b, pairs):
    return any(a in pair and b in pair for pair in pairs)


def substitution_cost(expected, heard):
    if expected == heard:
        return 0.0
    if heard == FLAP and expected in FLAP_MATCHES:
        return 0.0
    if is_vowel(expected) and is_vowel(heard):
        return 0.25 if _in_pairs(expected, heard, CLOSE_VOWELS) else 0.6
    if _in_pairs(expected, heard, EASY_PAIRS):
        return 0.25
    if _in_pairs(expected, heard, VOICING_PAIRS):
        return 0.5
    return 1.0


def deletion_cost(expected, last=False):
    if is_vowel(expected):
        return 0.6
    if last and expected in FINAL_STOPS:
        return 0.4
    return 1.0


def insertion_cost(heard):
    return 0.3 if is_vowel(heard) else 0.5


def cmu():
    global _cmu
    if _cmu is None:
        import cmudict

        _cmu = cmudict.dict()
    return _cmu


def words_of(text):
    return [w for w in re.sub(r"[^a-z' ]", " ", text.lower()).split() if w.strip("'")]


def expected_options(target):
    """Every way to say the target, as (phones, word index of each phone)."""
    words = words_of(target)
    if not words:
        return []

    per_word = []
    for word in words:
        prons = cmu().get(word) or cmu().get(word.replace("'", ""))
        if not prons:
            return []
        unique = []
        for pron in prons:
            phones = [re.sub(r"\d", "", p) for p in pron]
            if phones not in unique:
                unique.append(phones)
        per_word.append(unique)

    options = []
    for combo in product(*per_word):
        phones, owners = [], []
        for index, word_phones in enumerate(combo):
            phones.extend(word_phones)
            owners.extend([index] * len(word_phones))
        options.append((phones, owners))
        if len(options) >= MAX_PRONUNCIATIONS:
            break
    return options


def ipa_to_arpa(ipa_text):
    phones = []
    for token in ipa_text.split():
        i = 0
        while i < len(token):
            for key in _IPA_KEYS:
                if token.startswith(key, i):
                    phones.extend(IPA_TO_ARPA[key])
                    i += len(key)
                    break
            else:
                i += 1
    return phones


def align(expected, heard, owners=None):
    """Lines up the sounds that should be said with the sounds that were heard.

    Returns the total cost and one step per sound: (expected, heard, word).
    A missing sound has heard None; an extra sound has expected None. Extra
    sounds before and after the target cost too, so "kuching" or "dog" are
    not read as "cat" with a few extra sounds around it.
    """
    owners = owners or [0] * len(expected)
    n, m = len(expected), len(heard)
    cost = np.zeros((n + 1, m + 1))
    move = np.zeros((n + 1, m + 1), dtype=np.int8)

    for i in range(1, n + 1):
        cost[i][0] = cost[i - 1][0] + deletion_cost(expected[i - 1], _word_end(owners, i - 1))
        move[i][0] = 1
    for j in range(1, m + 1):
        cost[0][j] = cost[0][j - 1] + insertion_cost(heard[j - 1])
        move[0][j] = 2

    for i in range(1, n + 1):
        last = _word_end(owners, i - 1)
        for j in range(1, m + 1):
            choices = [
                (cost[i - 1][j - 1] + substitution_cost(expected[i - 1], heard[j - 1]), 0),
                (cost[i - 1][j] + deletion_cost(expected[i - 1], last), 1),
                (cost[i][j - 1] + insertion_cost(heard[j - 1]), 2),
            ]
            best = min(choices, key=lambda c: c[0])
            cost[i][j], move[i][j] = best

    total = float(cost[n][m])

    steps = []
    i, j = n, m
    while i > 0 or j > 0:
        step = move[i][j] if i > 0 and j > 0 else (1 if j == 0 else 2)
        if step == 0:
            steps.append((expected[i - 1], heard[j - 1], owners[i - 1]))
            i -= 1
            j -= 1
        elif step == 1:
            steps.append((expected[i - 1], None, owners[i - 1]))
            i -= 1
        else:
            # An extra sound belongs to the word before it (the first word at the start).
            steps.append((None, heard[j - 1], owners[i - 1] if i > 0 else 0))
            j -= 1
    steps.reverse()
    return total, steps


def _word_end(owners, index):
    return index == len(owners) - 1 or owners[index + 1] != owners[index]


def load_model():
    global _model, _processor, _load_error
    if _model is not None or _load_error is not None:
        return _model
    with _load_lock:
        if _model is None and _load_error is None:
            try:
                import torch
                from transformers import (
                    Wav2Vec2FeatureExtractor,
                    Wav2Vec2ForCTC,
                    Wav2Vec2PhonemeCTCTokenizer,
                )

                tokenizer = Wav2Vec2PhonemeCTCTokenizer.from_pretrained(PHONEME_MODEL, do_phonemize=False)
                extractor = Wav2Vec2FeatureExtractor.from_pretrained(PHONEME_MODEL)
                model = Wav2Vec2ForCTC.from_pretrained(PHONEME_MODEL)
                model.eval()
                torch.set_grad_enabled(False)
                cmu()
                _processor = (extractor, tokenizer)
                _model = model
            except Exception as error:
                _load_error = str(error)
    return _model


def load_in_background():
    def load():
        load_model()
        if _model is not None:
            print(f"PHONEME READY: {PHONEME_MODEL}", flush=True)
        else:
            print(f"PHONEME SCORING OFF: {_load_error}", flush=True)

    threading.Thread(target=load, daemon=True).start()


def is_ready():
    return _model is not None


def recognise_phonemes(audio):
    import torch

    model = load_model()
    if model is None:
        return None
    extractor, tokenizer = _processor
    with _run_lock:
        inputs = extractor(audio, sampling_rate=SAMPLE_RATE, return_tensors="pt")
        with torch.no_grad():
            logits = model(inputs.input_values).logits
        ids = torch.argmax(logits, dim=-1)
        text = tokenizer.batch_decode(ids)[0]
    return text


def consonant_errors(steps):
    """Sound mistakes worth telling the child about (extra sounds are left out)."""
    errors = []
    for index, (expected, heard, _) in enumerate(steps):
        if expected is None:
            continue
        last = all(later[0] is None for later in steps[index + 1:])
        if heard is None:
            if is_vowel(expected) or (last and expected in FINAL_STOPS):
                continue
            errors.append((expected, heard))
        elif is_vowel(expected):
            if is_vowel(heard) and substitution_cost(expected, heard) >= 0.6:
                errors.append((expected, heard))
        elif substitution_cost(expected, heard) >= 1.0:
            errors.append((expected, heard))
    return errors


def to_score(similarity, length, steps):
    errors = len([e for e in consonant_errors(steps) if not is_vowel(e[0])])
    penalty = MISTAKE_PENALTY * min(1.0, SHORT_WORD_PHONES / max(length, 1))
    by_errors = 100 - penalty * errors
    if similarity >= PERFECT_FROM:
        by_similarity = 100
    else:
        by_similarity = (similarity / PERFECT_FROM) ** 2 * 100
    return int(round(max(0.0, min(by_similarity, by_errors))))


def mistakes_from(steps):
    found = []
    for expected, heard in consonant_errors(steps):
        item = {"expected": friendly(expected), "heard": friendly(heard)}
        if item not in found:
            found.append(item)
    # Wrong consonants first, then missing sounds, then vowels.
    found.sort(key=lambda m: (m["heard"] is None, m["expected"] in _FRIENDLY_VOWELS))
    return found


_FRIENDLY_VOWELS = {FRIENDLY[v] for v in VOWELS}


def spell(phones):
    """Readable spelling of heard sounds, split into beats: k UW CH IY NG -> "koo-cheeng"."""
    if not phones:
        return ""
    beats, current, seen_vowel = [], "", False
    for index, phone in enumerate(phones):
        nxt = phones[index + 1] if index + 1 < len(phones) else None
        # Start a new beat before a consonant that leads into a vowel.
        if seen_vowel and not is_vowel(phone) and nxt is not None and is_vowel(nxt):
            beats.append(current)
            current, seen_vowel = "", False
        sound = SPELLING.get(phone, "")
        if phone == "IY" and nxt == "NG":
            sound = "i"
        current += sound
        seen_vowel = seen_vowel or is_vowel(phone)
    beats.append(current)
    return "-".join(b for b in beats if b)


def score_words(target, heard, said=""):
    """Scores each word of the target. said is what Whisper wrote, used as a safety net."""
    words = words_of(target)
    options = expected_options(target)
    if not options:
        return None

    best = None
    for expected, owners in options:
        total, steps = align(expected, heard, owners)
        similarity = 1.0 - total / max(len(expected), 1)
        if best is None or similarity > best[0]:
            best = (similarity, expected, owners, steps)
    _, expected, owners, steps = best

    said_words = set(words_of(said))
    results = []
    for index, word in enumerate(words):
        word_steps = [s for s in steps if s[2] == index]
        length = owners.count(index)
        cost = 0.0
        for k, (exp, got, _) in enumerate(word_steps):
            if exp is None:
                cost += insertion_cost(got)
            elif got is None:
                last = k == len(word_steps) - 1 or all(s[0] is None for s in word_steps[k + 1:])
                cost += deletion_cost(exp, last)
            else:
                cost += substitution_cost(exp, got)
        similarity = max(0.0, 1.0 - cost / max(length, 1))
        score = to_score(similarity, length, word_steps)
        heard_phones = [s[1] for s in word_steps if s[1] is not None]
        # A different word (KUCING or DOG for CAT) gets nothing, unless Whisper
        # clearly heard the target word itself.
        different = score < WRONG_WORD_BELOW and word not in said_words
        if different and not any(is_vowel(p) for p in heard_phones):
            # Only a stray consonant (e.g. the T of "eat"): the word was not said.
            heard_phones = []
        results.append({
            "word": word,
            "score": 0 if different else score,
            "heard": spell(heard_phones),
            "different": different,
            "mistakes": mistakes_from(word_steps),
        })

    overall = int(round(sum(r["score"] for r in results) / len(results)))
    return {
        "score": overall,
        "expected": expected,
        "words": results,
        "mistakes": _merge(r["mistakes"] for r in results),
        "heard_spelled": " ".join(r["heard"] for r in results if r["heard"]),
    }


def _merge(groups):
    merged = []
    for group in groups:
        for item in group:
            if item not in merged:
                merged.append(item)
    return merged


def assess_phonemes(ipa, target, said=""):
    heard = ipa_to_arpa(ipa)
    if not expected_options(target):
        return None
    if not heard:
        return {
            "score": 0,
            "expected": expected_options(target)[0][0],
            "heard": [],
            "ipa": ipa,
            "words": [
                {"word": w, "score": 0, "heard": "", "different": True, "mistakes": []}
                for w in words_of(target)
            ],
            "mistakes": [],
            "heard_spelled": "",
        }
    result = score_words(target, heard, said)
    result["heard"] = heard
    result["ipa"] = ipa
    return result


def assess(audio, target, said=""):
    if not expected_options(target):
        return None
    ipa = recognise_phonemes(audio)
    if ipa is None:
        return None
    return assess_phonemes(ipa, target, said)