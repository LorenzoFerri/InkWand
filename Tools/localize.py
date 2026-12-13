#!/usr/bin/env python3
"""Generate the iPad app's localisation tables from the source strings.

The app marks every user-visible string with ``L("...")``. This tool collects those
keys, translates the missing ones through an open-source translation API (no manual
editing anywhere), and writes
``Apps/iPad/InkWand/Resources/<lang>.lproj/Localizable.strings``.

Providers are tried in order: Google's public translate endpoint first (best German
for short UI labels, keeps placeholders), MyMemory as the keyless fallback. Both are
called without an account; there is no key to configure.

Usage:
    Tools/localize.py scan                 # list keys found in the sources
    Tools/localize.py sync                 # translate missing keys and write tables
    Tools/localize.py sync --languages de,fr,es
    Tools/localize.py check                # exit 1 if a language is missing keys
    Tools/localize.py cache                # show cache statistics

Format placeholders (``%@``, ``%d``) are masked before the request and restored
afterwards, so a translator can never drop or reorder them. If a provider still
returns something without the placeholder, the source text is kept and the tool
reports it instead of writing a broken format string.

Translations are cached in ``Tools/.localization-cache.json`` so repeated runs cost
no API requests. Nothing in the cache or in the ``.strings`` files is meant to be
edited by hand; change the source key instead and re-run ``sync``.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_DIR = ROOT / "Apps" / "iPad" / "InkWand"
RESOURCES_DIR = SOURCE_DIR / "Resources"
CACHE_PATH = ROOT / "Tools" / ".localization-cache.json"

SOURCE_LANGUAGE = "en"
DEFAULT_LANGUAGES = ("de",)

# L("...") with escaped quotes and \n. Keys never contain interpolation; formatted
# strings pass their values through String(format:) instead.
KEY_PATTERN = re.compile(r'\bL\(\s*"((?:[^"\\]|\\.)*)"\s*\)')
# printf-style placeholders that must survive translation.
PLACEHOLDER_PATTERN = re.compile(r"%(?:\d+\$)?[@dfsu]")

GOOGLE_URL = "https://translate.googleapis.com/translate_a/single"
MYMEMORY_URL = "https://api.mymemory.translated.net/get"
# Google answers a burst with HTTP 429 within a few requests, so the loop keeps a
# second between calls and waits it out instead of dropping to the fallback.
REQUEST_PAUSE_SECONDS = 1.0
THROTTLE_PAUSE_SECONDS = 25.0
MAX_ATTEMPTS = 4


class RateLimited(RuntimeError):
    """The provider asked us to slow down (HTTP 429)."""


def unescape(literal: str) -> str:
    return literal.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")


def escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def collect_keys() -> list[str]:
    keys: set[str] = set()
    for path in sorted(SOURCE_DIR.rglob("*.swift")):
        text = path.read_text(encoding="utf-8")
        for match in KEY_PATTERN.finditer(text):
            key = unescape(match.group(1))
            if key:
                keys.add(key)
    return sorted(keys)


# MARK: - Providers


def translate_google(text: str, language: str) -> str | None:
    params = urllib.parse.urlencode(
        {"client": "gtx", "sl": SOURCE_LANGUAGE, "tl": language, "dt": "t", "q": text}
    )
    request = urllib.request.Request(
        f"{GOOGLE_URL}?{params}",
        headers={"User-Agent": "Mozilla/5.0 (InkWand localizer)"},
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        if error.code == 429:
            raise RateLimited("google: 429 Too Many Requests") from error
        raise
    segments = payload[0] if payload else []
    translated = "".join(segment[0] for segment in segments if segment and segment[0])
    return translated.strip() or None


def translate_mymemory(text: str, language: str) -> str | None:
    params = urllib.parse.urlencode({"q": text, "langpair": f"{SOURCE_LANGUAGE}|{language}"})
    request = urllib.request.Request(
        f"{MYMEMORY_URL}?{params}",
        headers={"User-Agent": "InkWand-localizer/1.0"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.loads(response.read().decode("utf-8"))

    status = payload.get("responseStatus")
    if status != 200:
        detail = payload.get("responseDetails") or "unknown error"
        raise RuntimeError(f"API status {status}: {detail}")

    data = payload.get("responseData") or {}
    translated = (data.get("translatedText") or "").strip()
    if not translated:
        return None
    # MyMemory answers with a warning string when the daily quota is exhausted.
    if "MYMEMORY WARNING" in translated.upper():
        raise RuntimeError(translated)
    return translated


PROVIDERS = (
    ("google", translate_google),
    ("mymemory", translate_mymemory),
)


def tidy_translation(source: str, translated: str) -> str:
    """Cheap fixes the providers get wrong on short UI labels.

    A label that starts with a capital loses it in some replies, and a trailing
    ellipsis on progress labels is often dropped. Both are mechanical, not a
    translation decision, so they are repaired here.
    """
    result = translated
    if source[:1].isupper() and result[:1].islower():
        result = result[:1].upper() + result[1:]
    for mark in ("…", "...", ":"):
        if source.endswith(mark) and not result.endswith(mark):
            result = result.rstrip(".…: ") + mark
            break
    return result


# MARK: - Translation


def mask_placeholders(text: str) -> tuple[str, int]:
    """Replaces printf placeholders with numeric tokens the translator keeps."""
    counter = 0

    def replace(_: re.Match[str]) -> str:
        nonlocal counter
        counter += 1
        return f"%{counter}"

    return PLACEHOLDER_PATTERN.sub(replace, text), counter


def unmask_placeholders(text: str, count: int) -> str | None:
    """Restores the original placeholders, or returns None if any were lost."""
    if count == 0:
        return text
    for index in range(1, count + 1):
        if f"%{index}" not in text:
            return None
        text = text.replace(f"%{index}", "%@")
    return text


def translate_text(text: str, language: str) -> tuple[str | None, str | None]:
    """Returns (translation, provider). The translation is None when no provider worked."""
    masked, placeholder_count = mask_placeholders(text)
    for name, provider in PROVIDERS:
        for attempt in range(1, MAX_ATTEMPTS + 1):
            try:
                raw = provider(masked, language)
            except RateLimited:
                if attempt == MAX_ATTEMPTS:
                    break
                print(f"  … {name} is rate limiting, waiting {int(THROTTLE_PAUSE_SECONDS)}s")
                time.sleep(THROTTLE_PAUSE_SECONDS)
                continue
            except (urllib.error.URLError, RuntimeError, TimeoutError, json.JSONDecodeError, IndexError):
                time.sleep(0.6 * attempt)
                continue
            if not raw:
                break
            restored = unmask_placeholders(raw, placeholder_count)
            if restored is not None:
                return tidy_translation(text, restored), name
            break
    return None, None


def load_cache() -> dict[str, str]:
    if not CACHE_PATH.exists():
        return {}
    try:
        raw = json.loads(CACHE_PATH.read_text(encoding="utf-8"))
    except json.JSONDecodeError:
        return {}
    return {str(k): str(v) for k, v in raw.items() if isinstance(k, str)}


STRINGS_LINE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;\s*$')


def load_tables_into(cache: dict[str, str], languages: tuple[str, ...]) -> dict[str, str]:
    """Reads existing `.lproj` tables back into the cache.

    The cache is only an optimisation; the committed `.strings` files are the record.
    Rebuilding from them means a fresh checkout needs no API calls for known strings.
    """
    for language in languages:
        path = RESOURCES_DIR / f"{language}.lproj" / "Localizable.strings"
        if not path.exists():
            continue
        for line in path.read_text(encoding="utf-8").splitlines():
            match = STRINGS_LINE.match(line)
            if not match:
                continue
            key = cache_key(language, unescape(match.group(1)))
            cache.setdefault(key, unescape(match.group(2)))
    return cache


def save_cache(cache: dict[str, str]) -> None:
    CACHE_PATH.parent.mkdir(parents=True, exist_ok=True)
    ordered = dict(sorted(cache.items()))
    CACHE_PATH.write_text(json.dumps(ordered, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def cache_key(language: str, source_text: str) -> str:
    return f"{language}|{source_text}"


def translate_all(keys: list[str], languages: tuple[str, ...]) -> dict[str, str]:
    cache = load_tables_into(load_cache(), languages)
    pending = [
        (language, key)
        for language in languages
        for key in keys
        if cache_key(language, key) not in cache
    ]
    if not pending:
        print("Nothing to translate; cache covers every key.")
        return cache

    print(f"Translating {len(pending)} string(s) …")
    for index, (language, key) in enumerate(pending):
        if index and REQUEST_PAUSE_SECONDS:
            time.sleep(REQUEST_PAUSE_SECONDS)
        translated, provider = translate_text(key, language)
        if translated is None:
            print(f"  ! {language}: {key!r} lost its placeholder; keeping the source text")
            cache[cache_key(language, key)] = key
        else:
            cache[cache_key(language, key)] = translated
            preview = translated if len(translated) <= 64 else translated[:61] + "…"
            print(f"  {language} [{provider}] {key} -> {preview}")
        save_cache(cache)
    save_cache(cache)
    return cache


def write_source_table(keys: list[str]) -> None:
    """English table: the keys are already English, so it maps them to themselves.

    Written so the app always has a complete fallback and so the source strings can
    be reviewed without reading the code.
    """
    directory = RESOURCES_DIR / f"{SOURCE_LANGUAGE}.lproj"
    directory.mkdir(parents=True, exist_ok=True)
    lines = [f'"{escape(key)}" = "{escape(key)}";' for key in keys]
    (directory / "Localizable.strings").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"{SOURCE_LANGUAGE}.lproj: {len(lines)} source strings")


def write_tables(keys: list[str], languages: tuple[str, ...], cache: dict[str, str]) -> int:
    missing_total = 0
    for language in languages:
        directory = RESOURCES_DIR / f"{language}.lproj"
        directory.mkdir(parents=True, exist_ok=True)
        lines: list[str] = []
        missing: list[str] = []
        for key in keys:
            value = cache.get(cache_key(language, key))
            if not value:
                missing.append(key)
                continue
            lines.append(f'"{escape(key)}" = "{escape(value)}";')
        (directory / "Localizable.strings").write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"{language}.lproj: {len(lines)} translated, {len(missing)} missing")
        for key in missing:
            print(f"  missing: {key}")
        missing_total += len(missing)
    return missing_total


def parse_languages(value: str) -> tuple[str, ...]:
    languages = tuple(part.strip() for part in value.split(",") if part.strip())
    return languages or DEFAULT_LANGUAGES


def warn_about_info_plist(languages: tuple[str, ...]) -> None:
    """iOS only offers a language the app declares in `CFBundleLocalizations`."""
    plist_path = SOURCE_DIR.parent / "xtool-Info.plist"
    try:
        plist = plist_path.read_text(encoding="utf-8")
    except OSError:
        return
    match = re.search(r"<key>CFBundleLocalizations</key>\s*<array>(.*?)</array>", plist, re.S)
    declared = set(re.findall(r"<string>([^<]+)</string>", match.group(1))) if match else set()
    missing = [language for language in languages if language not in declared]
    if missing:
        print(
            f"\n! {plist_path.relative_to(ROOT)} does not declare {', '.join(missing)} in "
            "CFBundleLocalizations; add it or iOS will not use the translation."
        )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("scan", "sync", "check", "cache"))
    parser.add_argument("--languages", default=",".join(DEFAULT_LANGUAGES), help="comma separated, e.g. de,fr")
    args = parser.parse_args(argv)

    keys = collect_keys()
    if args.command == "scan":
        for key in keys:
            print(key)
        print(f"\n{len(keys)} key(s)")
        return 0

    if args.command == "cache":
        cache = load_cache()
        languages = sorted({key.split("|", 1)[0] for key in cache})
        print(f"{len(cache)} cached translation(s) across: {', '.join(languages) or 'none'}")
        return 0

    languages = parse_languages(args.languages)
    if args.command == "check":
        cache = load_tables_into(load_cache(), languages)
        missing = [
            (language, key)
            for language in languages
            for key in keys
            if cache_key(language, key) not in cache
        ]
        for language, key in missing:
            print(f"missing {language}: {key}")
        print(f"{len(keys)} key(s), {len(missing)} missing translation(s)")
        return 1 if missing else 0

    cache = translate_all(keys, languages)
    write_source_table(keys)
    missing = write_tables(keys, languages, cache)
    warn_about_info_plist(languages)
    if missing:
        print("\nSome strings are untranslated; run `Tools/localize.py sync` again.")
        return 1
    print("\nLocalisation tables are up to date.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
