#!/usr/bin/env python3
"""
Prototype for the proposed Neovim `protocol._method_uri_paths` table.

Walks the LSP metaModel type graph and reports every position where a
DocumentUri/URI value can appear, per method and slot. See UPSTREAM.md.

Usage:
    python3 scripts/gen_uri_paths.py [--stats] [--lua] [path/to/metaModel.json]

With no path, downloads the 3.18 metaModel (same version gen_lsp.lua pins).

Path segment conventions:
    'field'   object property
    '[]'      every element of an array
    '<KEY>'   the KEYS of a map are URIs (e.g. WorkspaceEdit.changes)
    '<*>'     descend into every map value
"""

import json
import sys
import urllib.request

META_URL = (
    "https://raw.githubusercontent.com/microsoft/language-server-protocol/"
    "gh-pages/_specifications/lsp/3.18/metaModel/metaModel.json"
)

URI_BASE = {"DocumentUri", "URI"}


def load(path=None):
    if path:
        with open(path) as f:
            return json.load(f)
    with urllib.request.urlopen(META_URL) as r:
        return json.load(r)


class Walker:
    def __init__(self, model):
        self.structures = {s["name"]: s for s in model["structures"]}
        self.aliases = {a["name"]: a for a in model.get("typeAliases", [])}
        self.field_names = set()

    def properties(self, name):
        """Properties of a structure, including extends/mixins."""
        st = self.structures.get(name)
        if not st:
            return []
        out = []
        for base in (st.get("extends") or []) + (st.get("mixins") or []):
            if base.get("kind") == "reference":
                out += self.properties(base["name"])
        return out + (st.get("properties") or [])

    def walk(self, t, path, seen, out):
        if not isinstance(t, dict):
            return
        kind = t.get("kind")

        if kind == "base":
            if t.get("name") in URI_BASE:
                out.append(tuple(path))
            return

        if kind == "reference":
            name = t["name"]
            if name in seen:  # cycle guard: structures are mutually recursive
                return
            if name in self.aliases:
                self.walk(self.aliases[name]["type"], path, seen | {name}, out)
                return
            for p in self.properties(name):
                pt = p.get("type", {})
                if pt.get("kind") == "base" and pt.get("name") in URI_BASE:
                    self.field_names.add(p["name"])
                self.walk(pt, path + [p["name"]], seen | {name}, out)
            return

        if kind == "array":
            self.walk(t.get("element", {}), path + ["[]"], seen, out)
            return

        if kind == "map":
            # The KEY may be a URI -- this is WorkspaceEdit.changes, the case
            # generic deep-map utilities get wrong.
            if (t.get("key") or {}).get("name") in URI_BASE:
                out.append(tuple(path + ["<KEY>"]))
            self.walk(t.get("value", {}), path + ["<*>"], seen, out)
            return

        if kind in ("or", "and"):
            for item in t.get("items", []):
                self.walk(item, path, seen, out)
            return

        if kind == "literal":
            for p in (t.get("value") or {}).get("properties", []) or []:
                pt = p.get("type", {})
                if pt.get("kind") == "base" and pt.get("name") in URI_BASE:
                    self.field_names.add(p["name"])
                self.walk(pt, path + [p["name"]], seen, out)
            return

        if kind == "tuple":
            for item in t.get("items", []):
                self.walk(item, path + ["[]"], seen, out)


def collect(model, slots=("params", "result")):
    w = Walker(model)
    messages = model["requests"] + model["notifications"]
    table = {}
    for m in messages:
        for slot in slots:
            t = m.get(slot)
            if not t:
                continue
            found = []
            w.walk(t, [], set(), found)
            if found:
                table.setdefault(m["method"], {})[slot] = sorted(set(found))
    return table, w, len(messages)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    flags = {a for a in sys.argv[1:] if a.startswith("--")}
    model = load(args[0] if args else None)
    table, w, n_messages = collect(model)

    if "--lua" in flags:
        print("-- Generated prototype -- see UPSTREAM.md")
        print("protocol._method_uri_paths = {")
        for method in sorted(table):
            print("  ['%s'] = {" % method)
            for slot in sorted(table[method]):
                entries = ", ".join(
                    "{ %s }" % ", ".join("'%s'" % s for s in p)
                    for p in table[method][slot]
                )
                print("    %s = { %s }," % (slot, entries))
            print("  },")
        print("}")
        return

    n_paths = sum(len(v) for slots in table.values() for v in slots.values())
    n_combos = sum(len(slots) for slots in table.values())
    print("messages (requests + notifications): %d" % n_messages)
    print("message/slot combos containing URIs: %d" % n_combos)
    print("distinct URI paths:                  %d" % n_paths)
    print("\nURI-typed field names (full graph):")
    print("  " + ", ".join(sorted(w.field_names)))
    print("\nMap-key positions (URI as key, not value):")
    for method in sorted(table):
        for slot, paths in sorted(table[method].items()):
            for p in paths:
                if "<KEY>" in p:
                    print("  %-44s %s.%s" % (method, slot, ".".join(p)))

    if "--stats" not in flags:
        print("\nSample paths:")
        shown = 0
        for method in sorted(table):
            for slot, paths in sorted(table[method].items()):
                for p in paths:
                    if len(p) > 2 and shown < 15:
                        print("  %-42s %s.%s" % (method, slot, ".".join(p)))
                        shown += 1


if __name__ == "__main__":
    main()
