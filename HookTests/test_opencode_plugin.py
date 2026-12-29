"""
CrewNotch's OpenCode plugins, loaded the way OpenCode 1 and 2 load them and
driven with the events those versions send (recorded from 1.19.6 and 2.6.7).
"""
import json
import os
import queue
import shutil
import subprocess
import tempfile
import unittest

from support import ROOT, NO_REPLY, fake_app, script_env

RESOURCES = os.path.join(ROOT, "CrewNotch", "Resources")
HOST = os.path.join(ROOT, "HookTests", "opencode_host.mjs")
NODE = shutil.which("node") or shutil.which("bun")

HERE, ELSEWHERE = "/work/here", "/work/elsewhere"
SESSIONS = {
    "ses_main": {"title": "Fix the login", "location": {"directory": HERE}},
    "ses_sub": {"title": "Look around", "location": {"directory": HERE}, "parentID": "ses_main"},
    "ses_other": {"title": "Something else", "location": {"directory": ELSEWHERE}},
}


def event(kind, session="ses_main", **data):
    return {"event": {"type": kind, "data": dict({"sessionID": session}, **data)}}


def call(session="ses_main", id="call_1", name="shell", **input):
    return [event("session.tool.input.started", session, id=id, name=name),
            event("session.tool.called", session, id=id, input=input)]


def asked(session="ses_main", id="per_1", **fields):
    request = {"id": id, "action": "shell", "resources": ["rm a.txt"], "save": ["rm *"],
               "source": {"type": "tool", "messageID": "msg_1", "id": "call_1"}}
    request.update(fields)
    return event("permission.asked", session, **request)


@unittest.skipUnless(NODE, "needs node or bun to run the plugins")
class PluginTestCase(unittest.TestCase):
    def setUp(self):
        # Laid out like CrewNotch installs them
        self.plugins = tempfile.mkdtemp(prefix="cn-oc")
        self.addCleanup(shutil.rmtree, self.plugins, True)
        os.mkdir(os.path.join(self.plugins, "crewnotch"))
        for source, target in (("crewnotch-opencode.js", "crewnotch.js"),
                               ("crewnotch-opencode-server.js", "crewnotch/server.js"),
                               ("crewnotch-opencode-tui.js", "crewnotch/tui.js")):
            shutil.copy(os.path.join(RESOURCES, source), os.path.join(self.plugins, target))
        with open(os.path.join(self.plugins, "package.json"), "w") as file:
            file.write('{"type": "module"}')  # OpenCode treats every plugin as a module

    def run_plugin(self, part, file, args, steps, reply=NO_REPLY):
        """Returns (messages the app got, permission answers OpenCode got)."""
        app = fake_app(self, reply)
        done = subprocess.run(
            [NODE, HOST, part, os.path.join(self.plugins, file)] + args,
            input="\n".join(json.dumps(step) for step in steps), capture_output=True, text=True,
            env=script_env(app.path), timeout=20)
        self.assertEqual(done.returncode, 0, done.stderr)
        messages = []
        while True:
            try:
                messages.append(app.messages.get(timeout=0.1))
            except queue.Empty:
                return messages, json.loads(done.stdout)["replies"]

    def server(self, steps, folders=(HERE,), reply=NO_REPLY):
        return self.run_plugin("server", "crewnotch/server.js", [json.dumps(SESSIONS)] + list(folders), steps, reply)

    def tui(self, steps, route="", tabs=()):
        return self.run_plugin("tui", "crewnotch/tui.js", [json.dumps(SESSIONS), route] + list(tabs), steps)[0]


def names(messages):
    return [(m["event"], m["status"]) for m in messages]


class ServerPluginTests(PluginTestCase):
    def test_a_whole_turn(self):
        messages, _ = self.server([
            event("session.created", projectID="p", location={"directory": HERE}),
            event("session.inbox.enqueued", inboxID="msg_1", item={"type": "user", "payload": {"text": " Fix it "}, "delivery": "steer"}),
            event("session.execution.started"),
            event("session.inbox.delivered", inboxID="msg_1"),
            event("session.renamed", title="Repair the login"),
            *call(command="npm test"),
            event("session.tool.success", id="call_1", content=[]),
            event("session.text.ended", text="Done."),
            event("session.execution.succeeded"),
        ])
        self.assertEqual(names(messages), [
            ("SessionStart", "waiting_for_input"), ("PostToolUse", "processing"), ("UserPromptSubmit", "processing"),
            ("TitleChanged", "metadata"), ("PreToolUse", "running_tool"), ("PostToolUse", "processing"), ("Stop", "waiting_for_input")])
        for message in messages:
            self.assertEqual((message["agent"], message["session_id"], message["cwd"]), ("opencode", "opencode:ses_main", HERE))
            # The background server isn't where the session is shown; tui.js reports that
            self.assertNotIn("pid", message)
        self.assertEqual(messages[2]["prompt"], "Fix it")
        self.assertEqual(messages[3]["title"], "Repair the login")
        self.assertEqual((messages[4]["tool"], messages[4]["tool_input"], messages[4]["tool_use_id"]), ("shell", {"command": "npm test"}, "call_1"))
        self.assertEqual(messages[6]["assistant_message"], "Done.")

    def test_one_report_however_many_folders_are_open(self):
        """OpenCode sends every copy of the plugin the events of all folders."""
        messages, _ = self.server(
            [event("session.execution.started"), event("session.execution.started", "ses_other")],
            folders=("/work/third", ELSEWHERE, HERE))
        self.assertEqual(sorted((m["session_id"], m["cwd"]) for m in messages),
                         [("opencode:ses_main", HERE), ("opencode:ses_other", ELSEWHERE)])

    def test_how_a_turn_can_end(self):
        messages, _ = self.server([
            event("session.execution.failed", error={"type": "api", "message": "rate limited"}),
            event("session.execution.interrupted", reason="superseded"),
            event("session.execution.interrupted", reason="user"),
            event("session.archived"),
        ])
        self.assertEqual(names(messages), [("Stop", "waiting_for_input"), ("Stop", "waiting_for_input"), ("SessionEnd", "ended")])
        self.assertEqual(messages[0]["message"], "rate limited")

    def test_compaction(self):
        messages, _ = self.server([event("session.compaction.started", reason="auto"), event("session.compaction.ended", reason="auto", text="")])
        self.assertEqual(names(messages), [("PreCompact", "compacting"), ("PostCompact", "processing")])

    def test_unknown_session_is_ignored(self):
        self.assertEqual(self.server([event("session.execution.started", "ses_gone")])[0], [])

    def test_question_is_shown_until_answered(self):
        messages, _ = self.server([
            {"event": {"type": "form.created", "data": {"form": {
                "id": "frm_1", "sessionID": "ses_main", "title": "Questions",
                "fields": [{"key": "q0", "title": "Color", "description": "Which color?", "type": "string"}]}}}},
            event("form.replied", id="frm_1", answer={"q0": "Red"}),
        ])
        self.assertEqual(names(messages), [("PermissionRequest", "waiting_for_approval"), ("PostToolUse", "processing")])
        self.assertFalse(messages[0]["can_respond"])
        self.assertEqual(messages[0]["tool_input"], {"question": "Which color?"})
        self.assertEqual([m["tool_use_id"] for m in messages], ["frm_1", "frm_1"])


class ServerApprovalTests(PluginTestCase):
    def answers(self, reply, *steps):
        return self.server([*call(command="rm a.txt"), *(steps or [asked()]), {"wait": 600}], reply=reply)

    def test_request_shows_the_real_command(self):
        messages, _ = self.answers({"decision": "allow"})
        request = messages[-1]
        self.assertEqual((request["event"], request["can_respond"], request["tool"], request["tool_use_id"]),
                         ("PermissionRequest", True, "shell", "per_1"))
        self.assertEqual(request["tool_input"], {"command": "rm a.txt", "patterns": "rm a.txt"})
        self.assertEqual(request["permission_suggestions"], [{"type": "opencodeAlways", "patterns": ["rm *"]}])

    def test_edit_shows_the_change(self):
        messages, _ = self.server([
            *call(name="edit", path="a.txt", oldString="one", newString="two"),
            asked(action="edit", resources=["a.txt"]), {"wait": 600}])
        self.assertEqual(messages[-1]["tool_input"],
                         {"file_path": "a.txt", "old_string": "one", "new_string": "two", "patterns": "a.txt"})

    def test_answers_reach_opencode(self):
        for reply, expected in (
            ({"decision": "allow"}, {"decision": "once"}),
            ({"decision": "allow", "updated_permissions": [{"type": "opencodeAlways"}]}, {"decision": "always"}),
            ({"decision": "deny", "reason": "Use ls"}, {"decision": "reject", "message": "Use ls"}),
        ):
            with self.subTest(reply=reply):
                self.assertEqual(self.answers(reply)[1], [dict({"sessionID": "ses_main", "requestID": "per_1"}, **expected)])

    def test_no_answer_leaves_the_prompt_to_opencode(self):
        self.assertEqual(self.answers(NO_REPLY)[1], [])

    def test_auto_mode_never_reaches_the_notch(self):
        """`opencode --auto` answers its own requests at once."""
        messages, replies = self.answers({"decision": "allow"}, asked(), event("permission.replied", requestID="per_1", reply="once"))
        self.assertEqual(names(messages), [("PreToolUse", "running_tool")])
        self.assertEqual(replies, [])

    def test_answered_in_the_terminal(self):
        messages, _ = self.answers(NO_REPLY, asked(), {"wait": 500}, event("permission.replied", requestID="per_1", reply="once"))
        self.assertEqual((messages[-1]["event"], messages[-1]["tool_use_id"]), ("PostToolUse", "per_1"))

    def test_subagent_request_shows_on_the_session_the_user_started(self):
        messages, replies = self.server([
            event("session.execution.started", "ses_sub"), *call("ses_sub", command="rm a.txt"), asked("ses_sub"), {"wait": 600},
            event("session.execution.succeeded", "ses_sub")], reply={"decision": "allow"})
        self.assertEqual(names(messages), [("PermissionRequest", "waiting_for_approval")])
        self.assertEqual(messages[0]["session_id"], "opencode:ses_main")
        self.assertEqual(messages[0]["tool_input"]["command"], "rm a.txt")
        self.assertEqual(replies[0]["sessionID"], "ses_sub")


class TerminalPluginTests(PluginTestCase):
    def test_reports_the_terminal_showing_the_session(self):
        for shown in ({"route": "ses_main"}, {"route": "ses_sub"}, {"tabs": ["ses_main"]}):
            with self.subTest(**shown):
                [message] = self.tui([event("session.execution.started")], **shown)
                self.assertEqual((message["session_id"], message["status"], message["cwd"]), ("opencode:ses_main", "metadata", HERE))
                self.assertGreater(message["pid"], 0)

    def test_other_terminals_stay_quiet(self):
        self.assertEqual(self.tui([event("session.execution.started")], route="ses_other"), [])
        self.assertEqual(self.tui([event("session.execution.started")]), [])


class Version1PluginTests(PluginTestCase):
    def v1(self, steps, directory=HERE, worktree=HERE, reply=NO_REPLY):
        return self.run_plugin("v1", "crewnotch.js", [directory, worktree], steps, reply)

    def test_turn(self):
        messages, _ = self.v1([
            {"hook": ["chat.message", {"sessionID": "ses_1"}, {"parts": [{"type": "text", "text": "Fix it"}]}], "wait": 60},
            {"hook": ["tool.execute.before", {"sessionID": "ses_1", "callID": "c1", "tool": "bash"}, {"args": {"command": "ls"}}], "wait": 60},
            {"event": {"type": "session.idle", "properties": {"sessionID": "ses_1"}}},
        ])
        self.assertEqual(names(messages), [("UserPromptSubmit", "processing"), ("PreToolUse", "running_tool"), ("Stop", "waiting_for_input")])

    def test_folder_outside_a_repo(self):
        messages, _ = self.v1([{"event": {"type": "session.idle", "properties": {"sessionID": "ses_1"}}}], worktree="/")
        self.assertEqual(messages[0]["cwd"], HERE)

    def test_version_2_can_load_the_file(self):
        """Version 2 shows an error for a plugin without `id` and `setup`."""
        self.assertEqual(self.run_plugin("server", "crewnotch.js", [json.dumps(SESSIONS), HERE], [event("session.execution.started")])[0], [])


if __name__ == "__main__":
    unittest.main()
