"""The click steps `init` and `spec-init` cannot do through the API, as data.

One `item` per MANUAL line, in the same order and with the same text, so `--manual-json` and the
text output never disagree. `field_check` is the read that tells whether a click took: a custom
field ClickUp returns is compared with the type and options the plan asked for.
"""
from __future__ import annotations

import re
from typing import Any, Dict, List, Optional

from trackers.core import norm

APP = "https://app.clickup.com"
# how a person adds a field (the words in the click list) -> the API types that fit
FIELD_TYPES = {
    "short text": ("short_text", "text"),
    "labels": ("labels",),
    "drop down": ("drop_down",),
    "number": ("number",),
    "checkbox": ("checkbox",),
    "relationship": ("list_relationship", "tasks"),
}
_RELATED_RE = re.compile(r'relationship to the "([^"]+)" list')


def field_spec(how: str) -> Dict[str, Any]:
    """`fieldType`, `apiTypes`, `options` and `relatedList` from a click-list type such as
    `drop down: critical/high/medium/low` or `relationship to the "Bugs" list`."""
    how = str(how or "").strip()
    head, _, rest = how.partition(":")
    head = head.strip()
    if head.startswith("relationship"):
        m = _RELATED_RE.fullmatch(how)
        return {"fieldType": "relationship", "apiTypes": list(FIELD_TYPES["relationship"]),
                "options": [], "relatedList": m.group(1) if m else None}
    options = [o.strip() for o in rest.split("/") if o.strip()] if rest else []
    return {"fieldType": head, "apiTypes": list(FIELD_TYPES.get(head, ())), "options": options,
            "relatedList": None}


def list_url(workspace: str, list_id: Optional[str]) -> Optional[str]:
    return f"{APP}/{workspace}/v/li/{list_id}" if list_id else None


def folder_url(workspace: str, folder_id: str) -> str:
    return f"{APP}/{workspace}/v/f/{folder_id}"


def item(text: str, kind: str, name: str, *, list_name: Optional[str] = None,
         list_id: Optional[str] = None, lists: Optional[List[str]] = None, how: str = "",
         action: str = "add", workspace: str = "") -> Dict[str, Any]:
    """One pending step. `scope` is `list` (one list) or `folder` (the QA folder, so every list
    under it gets it). `action` is `add`, or `change-type` for a field that exists with the
    wrong type (a person decides that one: the browser step never changes what exists)."""
    scope = "list" if list_name is not None else "folder"
    out: Dict[str, Any] = {
        "key": f"{'list:' + list_name if list_name is not None else 'folder'}|{kind}:{name}",
        "text": text, "scope": scope, "kind": kind, "action": action, "name": name,
        "list": ({"name": list_name, "id": list_id, "url": list_url(workspace, list_id)}
                 if list_name is not None else None),
        "lists": list(lists or ([list_name] if list_name is not None else [])),
    }
    if kind == "field":
        out.update(field_spec(how))
    return out


def _option_names(field: dict) -> List[str]:
    opts = ((field.get("type_config") or {}).get("options")) or []
    return [str(o.get("name") or o.get("label") or "") for o in opts if isinstance(o, dict)]


def field_check(field: dict, how: str, *, list_name: Optional[str], name: str) -> Dict[str, Any]:
    """What the API read shows for a field the plan needs: its id and type, and `ok` when the type
    fits and every option the plan names is there."""
    spec = field_spec(how)
    ftype = str(field.get("type") or "")
    have = {norm(o) for o in _option_names(field)}
    type_ok = not spec["apiTypes"] or not ftype or ftype in spec["apiTypes"]
    return {"scope": "list" if list_name is not None else "folder", "list": list_name, "name": name,
            "id": str(field.get("id")), "type": ftype, "ok": type_ok and all(norm(o) in have for o in spec["options"]),
            "missingOptions": [o for o in spec["options"] if norm(o) not in have]}


def plan(verb: str, items: List[Dict[str, Any]], present: List[Dict[str, Any]], *, workspace: str,
         folder_id: str, folder_name: Optional[str], pending_views: List[Dict[str, str]],
         counts: Dict[str, int], target: Optional[str] = None) -> Dict[str, Any]:
    for n, it in enumerate(items, 1):
        it["n"] = n
    out = {"verb": verb, "workspace": workspace,
           "folder": {"id": folder_id, "name": folder_name, "url": folder_url(workspace, folder_id)},
           "items": items, "present": present, "pendingViews": pending_views,
           "done": not items and all(p["ok"] for p in present), "summary": counts}
    if target is not None:
        out["target"] = target
    return out
