"""`init --manual-json` and `spec-init --manual-json`: the click steps the API cannot do, as data.

The JSON must say the same as the MANUAL lines (same steps, same order, same words) and is the
verification read the browser step uses: a step that is done drops out of `items`, and a field
that is there shows in `present` with its type and options checked.
"""
from __future__ import annotations

import contextlib
import io
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "qa-kit" / "scripts"))
import offline_guard  # noqa: E402,F401  (first: no test reaches the network)

import test_clickup_init as init_tests  # noqa: E402
import test_spec_clickup_structure as spec_tests  # noqa: E402
from trackers import cli, clickup  # noqa: E402

WS = "9001"  # ids.workspace in the init fixture


def run_cli(project, fake, *argv):
    out, err = io.StringIO(), io.StringIO()
    with mock.patch.object(clickup, "transport_for", lambda ctx: fake), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = cli.main(list(argv) + ["--project", str(project)])
    return rc, out.getvalue(), err.getvalue()


class InitManualJson(init_tests.InitBase):
    def plan(self, fake):
        rc, out, err = run_cli(self.tmp, fake, "init", "--manual-json")
        self.assertEqual(rc, 0, err)
        self.assertEqual(len(out.splitlines()), 1, out)  # the JSON object is all of stdout
        return json.loads(out)

    def text_steps(self, fake):
        rc, out, err = run_cli(self.tmp, fake, "init")
        self.assertEqual(rc, 0, err)
        return [ln.split(". ", 1)[1] for ln in out.splitlines() if ln.startswith("MANUAL\t")]

    def short_fake(self):
        """Every list there; Bugs lacks Severity and Case and two statuses, Runs lacks Build."""
        fake = init_tests.InitFake()
        self.seed_complete(fake)
        fake.fields["905"] = [f for f in fake.fields["905"] if f["name"] not in ("Severity", "Case")]
        fake.fields["904"] = [f for f in fake.fields["904"] if f["name"] != "Build"]
        fake.lists["905"]["statuses"] = [{"status": s} for s in init_tests.BUG_STATUSES
                                         if s not in ("triaged", "retest")]
        return fake

    def test_items_say_what_the_manual_lines_say_in_order(self):
        fake = self.short_fake()
        plan = self.plan(fake)
        self.assertEqual([i["text"] for i in plan["items"]], self.text_steps(fake))
        self.assertEqual([i["n"] for i in plan["items"]], list(range(1, len(plan["items"]) + 1)))
        self.assertEqual(fake.calls, [])  # a read: nothing is written

    def test_items_carry_list_kind_type_and_options(self):
        plan = self.plan(self.short_fake())
        by_key = {i["key"]: i for i in plan["items"]}
        self.assertEqual(sorted(by_key), ["list:Bugs|field:Case", "list:Bugs|field:Severity",
                                          "list:Bugs|status:retest", "list:Bugs|status:triaged",
                                          "list:Runs|field:Build"])
        sev = by_key["list:Bugs|field:Severity"]
        self.assertEqual(sev["scope"], "list")
        self.assertEqual(sev["list"], {"name": "Bugs", "id": "905",
                                       "url": f"https://app.clickup.com/{WS}/v/li/905"})
        self.assertEqual((sev["kind"], sev["action"], sev["name"]), ("field", "add", "Severity"))
        self.assertEqual((sev["fieldType"], sev["apiTypes"], sev["options"]),
                         ("drop down", ["drop_down"], ["critical", "high", "medium", "low"]))
        self.assertEqual(by_key["list:Bugs|field:Case"]["fieldType"], "relationship")
        self.assertEqual(by_key["list:Runs|field:Build"]["apiTypes"], ["short_text", "text"])
        status = by_key["list:Bugs|status:triaged"]
        self.assertEqual((status["kind"], status["name"], status["list"]["id"]), ("status", "triaged", "905"))
        self.assertNotIn("fieldType", status)
        self.assertEqual(plan["folder"]["id"], init_tests.FOLDER)
        self.assertEqual(plan["pendingViews"], [{"list": "Bugs", "view": "Open by severity", "needsField": "Severity"},
                                                {"list": "Bugs", "view": "By case", "needsField": "Case"}])
        self.assertFalse(plan["done"])

    def test_a_step_missing_from_several_lists_is_one_folder_item(self):
        fake = init_tests.InitFake()
        self.seed_complete(fake)
        for lid in ("901", "902"):
            fake.fields[lid] = [f for f in fake.fields[lid] if f["name"] != "Level"]
        plan = self.plan(fake)
        self.assertEqual(len(plan["items"]), 1)
        level = plan["items"][0]
        self.assertEqual((level["key"], level["scope"], level["list"]), ("folder|field:Level", "folder", None))
        self.assertEqual(level["lists"], ["Core: Sign-in", "Module: Events"])
        self.assertEqual(level["options"], ["Beginner", "Needs setup", "Technical"])
        self.assertEqual(plan["folder"]["url"], f"https://app.clickup.com/{WS}/v/f/{init_tests.FOLDER}")

    def test_a_click_that_took_drops_out_and_reads_back_as_present(self):
        fake = self.short_fake()
        self.assertIn("list:Runs|field:Build", [i["key"] for i in self.plan(fake)["items"]])
        fake.fields["904"].append({"id": "cf-build", "name": "Build", "type": "short_text"})
        plan = self.plan(fake)
        self.assertNotIn("list:Runs|field:Build", [i["key"] for i in plan["items"]])
        build = next(p for p in plan["present"] if (p["list"], p["name"]) == ("Runs", "Build"))
        self.assertEqual((build["id"], build["type"], build["ok"]), ("cf-build", "short_text", True))

    def test_a_field_of_the_wrong_type_or_options_is_present_but_not_ok(self):
        fake = self.short_fake()
        fake.fields["905"].append({"id": "cf-sev", "name": "Severity", "type": "short_text"})
        fake.fields["905"].append({"id": "cf-case", "name": "Case", "type": "list_relationship"})
        plan = self.plan(fake)
        sev = next(p for p in plan["present"] if p["name"] == "Severity")
        self.assertFalse(sev["ok"])
        case = next(p for p in plan["present"] if p["name"] == "Case")
        self.assertTrue(case["ok"])
        fake.fields["905"][-2] = {"id": "cf-sev", "name": "Severity", "type": "drop_down",
                                  "type_config": {"options": [{"name": n} for n in ("critical", "high", "low")]}}
        sev = next(p for p in self.plan(fake)["present"] if p["name"] == "Severity")
        self.assertEqual((sev["ok"], sev["missingOptions"]), (False, ["medium"]))

    def test_done_only_when_nothing_is_left_and_every_field_fits(self):
        fake = init_tests.InitFake()
        self.seed_complete(fake)
        plan = self.plan(fake)
        self.assertEqual(plan["items"], [])
        self.assertFalse(plan["done"])  # the seed's fields are all short text: Level is not a drop down
        kinds = {"Role": ("labels", []), "Level": ("drop_down", ["Beginner", "Needs setup", "Technical"]),
                 "Last check result": ("drop_down", ["pass", "fail", "blocked", "deferred", "error"]),
                 "Linked bugs": ("list_relationship", []), "Severity": ("drop_down", ["critical", "high", "medium", "low"]),
                 "Case": ("tasks", []), "Retest result": ("drop_down", ["passed", "still failing"]),
                 "Passed": ("number", []), "Failed": ("number", []), "Blocked": ("number", [])}
        for fields in fake.fields.values():
            for f in fields:
                if f["name"] in kinds:
                    f["type"], options = kinds[f["name"]]
                    f["type_config"] = {"options": [{"name": o} for o in options]}
        plan = self.plan(fake)
        self.assertEqual([p for p in plan["present"] if not p["ok"]], [])
        self.assertTrue(plan["done"])

    def test_text_output_is_unchanged_by_the_new_flag(self):
        fake = self.short_fake()
        rc, out, _ = run_cli(self.tmp, fake, "init")
        self.assertEqual(rc, 0)
        self.assertTrue(out.splitlines()[-1].startswith("SUMMARY "))
        self.assertIn('MANUAL\t1. In list "Runs": add custom field "Build" (short text)', out.splitlines())

    def test_manual_json_refuses_apply_and_other_verbs(self):
        for argv in (["init", "--manual-json", "--apply"], ["push-plan", "--manual-json"]):
            fake = self.short_fake()
            rc, out, err = run_cli(self.tmp, fake, *argv)
            self.assertEqual((rc, out), (2, ""), argv)
            self.assertIn("--manual-json", err)
            self.assertEqual(fake.calls, [])

    def test_manual_json_refuses_a_backend_without_click_steps(self):
        cfg_path = self.cfg_path
        data = json.loads(cfg_path.read_text(encoding="utf-8"))
        data["backend"] = "local"
        cfg_path.write_text(json.dumps(data), encoding="utf-8")
        rc, out, err = run_cli(self.tmp, init_tests.InitFake(), "init", "--manual-json")
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("no click steps", err)


class SpecInitManualJson(spec_tests.SpecBase):
    def plan(self):
        rc, lines, err = self.tracker("spec-init", "--manual-json", apply=False)
        self.assertEqual(rc, 0, err)
        self.assertEqual(len(lines), 1, lines)
        return json.loads(lines[0])

    def test_folder_steps_as_items_and_no_writes(self):
        self.fake.drop_field("Needs a person's review")
        self.fake.statuses.remove("blocked")
        before = self.cfg_path.read_text(encoding="utf-8")
        plan = self.plan()
        self.assertEqual((plan["verb"], plan["target"]), ("spec-init", spec_tests.TARGET))
        self.assertEqual([i["key"] for i in plan["items"]],
                         ["folder|status:blocked", "folder|field:Needs a person's review"])
        self.assertEqual(plan["items"][1]["apiTypes"], ["checkbox"])
        _, text, _ = self.tracker("spec-init", apply=False)
        self.assertEqual([i["text"] for i in plan["items"]],
                         [ln.split(". ", 1)[1] for ln in text if ln.startswith("MANUAL\t")])
        self.assertEqual(self.fake.calls, [])
        self.assertEqual(self.cfg_path.read_text(encoding="utf-8"), before)

    def test_wrong_type_is_a_change_type_item(self):
        next(f for f in self.fake.folder_fields if f["name"] == "Role")["type"] = "labels"
        item = self.plan()["items"][0]
        self.assertEqual((item["key"], item["action"]), ("folder|field:Role", "change-type"))

    def test_complete_folder_is_done(self):
        plan = self.plan()
        self.assertEqual(plan["items"], [])
        self.assertEqual(sorted(p["name"] for p in plan["present"]),
                         sorted(name for _, name, _ in spec_tests.FOLDER_FIELDS))
        self.assertTrue(plan["done"])


if __name__ == "__main__":
    unittest.main()
