#!/usr/bin/env python3
"""Convert a menu-flow JSON file (menus/*.json) into sql/04_menus.sql (menus + opening hours).

Usage:  python3 tools/menus_to_sql.py menus/cwru_menus.json > sql/04_menus.sql
Then paste sql/04_menus.sql into the Supabase SQL Editor and run it. Safe to re-run.

INPUT (the JSON):
  {"reusable_option_groups": {...},
   "locations": [{"location_id", "display_name", "hours": "Mon–Fri, 11am–7pm and Sat, 9am–1pm",
                  "categories": [{"category_name", "items": [{"item_name", "available", "steps": [...]}]}]}]}
  A step holds its own "options" or points at a reusable group with "option_group_ref"
  ("step_label" renames a reused group, e.g. PIZZA SLICE 1 / PIZZA SLICE 2).
  An option can open a nested sub-flow via "post_protein_ref" or "option_group_ref".
  max_select: a number caps how many can be picked; null / missing / 0 / -1 mean no cap.
  Locations are matched to the database by name, ignoring case, accents, punctuation and a
  leading "The" (ALIASES below covers the rest).

OUTPUT stored in mealswipe.locations.menu (what the website reads):
  {"categories":[{"name","items":[{"name","available","cal","tags",
     "steps":[{"title","required","max","options":[{"label","default","disabled","then":[<steps>]}]}]}]}]}
  Hours become rows in mealswipe.location_hours (replacing that location's old rows).
"""
import json, re, sys, unicodedata, datetime

ALIASES = {"pk_at_cwru": "PK @ CWRU"}             # JSON location_id -> exact name in mealswipe.locations
FIXES = {"CHOOSE YOU DRESSING": "CHOOSE YOUR DRESSING"}
WARN = []

def key(name):          # must match SQL_KEY below
    s = unicodedata.normalize("NFKD", name.lower())
    s = "".join(c for c in s if not unicodedata.combining(c))
    s = re.sub(r"^the\s+", "", s)
    return re.sub(r"[^a-z0-9]", "", s)

SQL_KEY = ("regexp_replace(regexp_replace(translate(lower(name), 'áàâäãéèêëíìîïóòôöõúùûüçñ', "
           "'aaaaaeeeeiiiiooooouuuucn'), '^the\\s+', ''), '[^a-z0-9]', '', 'g')")

# ---------------------------------------------------------------- menus
def cap(g, single):
    if single: return 1
    m = g.get("max_select")
    return m if isinstance(m, int) and m > 0 else None

def step(st, groups, where):
    g = groups[st["option_group_ref"]] if "options" not in st and "option_group_ref" in st else st
    single = g.get("selection_mode", "single_radio").startswith("single")
    mx = cap(g, single)
    opts, seen_default = [], False
    for o in g["options"]:
        if o.get("excluded_from_flow") or o.get("deprecated_noop"):
            continue
        out = {"label": o["label"]}
        if o.get("default") and not o.get("disabled"):
            if mx == 1 and seen_default:
                WARN.append(f"{where}: more than one default in '{g.get('header_text')}', kept the first")
            else:
                out["default"] = True; seen_default = True
        if o.get("disabled"): out["disabled"] = True
        then = []
        if "post_protein_ref" in o:
            then = [step(s, groups, where) for s in groups[o["post_protein_ref"]]["steps"]]
        elif "option_group_ref" in o:
            then = [step({"option_group_ref": o["option_group_ref"]}, groups, where)]
        if then: out["then"] = then
        opts.append(out)
    live = [o for o in opts if not o.get("disabled")]
    if g.get("required") and mx == 1 and len(live) == 1 and not seen_default and "then" not in live[0]:
        live[0]["default"] = True          # only one choice: pick it for the friend
    title = st.get("step_label") or g.get("header_text", "")
    return {"title": FIXES.get(title, title), "required": bool(g.get("required")), "max": mx, "options": opts}

def menu(loc, groups):
    cats = []
    for c in loc["categories"]:
        items = []
        for it in c["items"]:
            out = {"name": it["item_name"], "available": it.get("available", True),
                   "steps": [step(s, groups, f'{loc["display_name"]} / {it["item_name"]}') for s in it.get("steps", [])]}
            if it.get("calories"): out["cal"] = it["calories"]
            if it.get("dietary_tags"): out["tags"] = it["dietary_tags"]
            items.append(out)
        cats.append({"name": c["category_name"], "items": items})
    return {"categories": cats}

# ---------------------------------------------------------------- hours
DAYS = {"sun": 0, "mon": 1, "tue": 2, "tues": 2, "wed": 3, "thu": 4, "thur": 4, "thurs": 4, "fri": 5, "sat": 6}
MONTHS = {m: i + 1 for i, m in enumerate("jan feb mar apr may jun jul aug sep oct nov dec".split())}
TIME = r"(\d{1,2}(?::\d{2})?\s*(?:am|pm)|noon|midnight)"

def t24(s):
    s = s.strip().lower()
    if s == "noon": return "12:00"
    if s == "midnight": return "00:00"
    m = re.fullmatch(r"(\d{1,2})(?::(\d{2}))?\s*(am|pm)", s)
    h, mi = int(m.group(1)) % 12, int(m.group(2) or 0)
    return f"{h + (12 if m.group(3) == 'pm' else 0):02d}:{mi:02d}"

def days(s):
    s = s.strip().lower().replace("—", "–").replace("-", "–")
    if s in ("daily", "every day", "mon–sun", "sun–sat"): return list(range(7))
    out = []
    for part in [p.strip() for p in re.split(r"[,&/]|\band\b", s) if p.strip()]:
        a, _, b = part.partition("–")
        a, b = DAYS[a.strip()[:5].rstrip(".")], DAYS[(b or a).strip()[:5].rstrip(".")]
        d = a
        while True:
            out.append(d)
            if d == b: break
            d = (d + 1) % 7
    return out

def hours(text, today):
    """-> ("rows", [(dow, opens, closes)]) | ("closed", (start_date, reopen_date)) | ("unknown", None)"""
    t = text.strip()
    m = re.fullmatch(r"closed from (\w+)\.? (\d{1,2})(?:st|nd|rd|th)? to (\w+)\.? (\d{1,2})(?:st|nd|rd|th)?\.?", t.lower())
    if m:
        y = today.year
        start = datetime.date(y, MONTHS[m.group(1)[:3]], int(m.group(2)))
        end = datetime.date(y, MONTHS[m.group(3)[:3]], int(m.group(4)))
        if end < start: end = end.replace(year=y + 1)
        return "closed", (start, end + datetime.timedelta(days=1))
    rows = []
    for seg in re.split(r"\s+and\s+(?=[A-Za-z]{3})", t):
        m = re.fullmatch(r"\s*(.+?),\s*" + TIME + r"\s*[–—-]\s*" + TIME + r"\s*", seg, re.I)
        if not m: return "unknown", None
        try:
            ds = days(m.group(1))
        except KeyError:
            return "unknown", None
        o, c = t24(m.group(2)), t24(m.group(3))
        if o == c: c = "24:00" if o == "00:00" else c
        if o == c: return "unknown", None
        rows += [(d, o, c) for d in ds]
    return "rows", rows

# ---------------------------------------------------------------- output
def q(s): return s.replace("'", "''")

def main(path):
    d = json.load(open(path))
    groups, today = d.get("reusable_option_groups", {}), datetime.date.today()
    out = [f"-- Generated by tools/menus_to_sql.py from {path} on {today}. Safe to re-run.",
           "-- Locations are matched by name (case, accents, punctuation and a leading 'The' ignored)."]
    keys = []
    for loc in d["locations"]:
        name = ALIASES.get(loc["location_id"], loc["display_name"])
        k = key(name); keys.append((loc["display_name"], k))
        match = f"{SQL_KEY} = '{k}'"
        mj = json.dumps(menu(loc, groups), ensure_ascii=False, separators=(",", ":"))
        assert "$menu$" not in mj
        out.append(f"\n-- {loc['display_name']}")
        out.append(f"update mealswipe.locations set menu = $menu${mj}$menu$::jsonb where {match};")
        if loc.get("hours"):
            kind, val = hours(loc["hours"], today)
            if kind == "rows":
                out.append(f"-- hours: {loc['hours']}")
                out.append(f"delete from mealswipe.location_hours where location_id in (select id from mealswipe.locations where {match});")
                vals = ", ".join(f"({dw}, '{o}', '{c}')" for dw, o, c in val)
                out.append("insert into mealswipe.location_hours (location_id, dow, opens, closes) "
                           f"select l.id, v.dow, v.opens::time, v.closes::time from mealswipe.locations l, (values {vals}) v(dow, opens, closes) "
                           f"where {SQL_KEY.replace('(name)', '(l.name)')} = '{k}';")
            elif kind == "closed":
                out.append(f"-- hours: {loc['hours']}  (marked closed until {val[1]}; regular hours not in the JSON)")
                out.append(f"update mealswipe.locations set closed_until = '{val[1]} 00:00 America/New_York'::timestamptz where {match};")
            else:
                WARN.append(f"{loc['display_name']}: could not read hours '{loc['hours']}', kept existing hours")
    for w in WARN: out.append(f"-- WARNING: {w}")
    vals = ", ".join(f"('{q(n)}', '{k}')" for n, k in keys)
    out.append("\n-- Check: every row here is a JSON location with NO matching database location (add it, or add an alias).")
    out.append(f"select v.json_name as not_found from (values {vals}) v(json_name, k) "
               f"where not exists (select 1 from mealswipe.locations where {SQL_KEY} = v.k);")
    print("\n".join(out))
    for w in WARN: print("WARNING:", w, file=sys.stderr)

main(sys.argv[1])
