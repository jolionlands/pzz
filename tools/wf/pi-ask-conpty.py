"""Exercise the interactive Pi ask schema and both terminals' answer paths.

Run with python tools/wf/pi-ask-conpty.py path/to/pz.exe.
"""
import importlib.util
import sys
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("center_answer", Path(__file__).with_name("center-answer-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def exercise(exe, explicit):
    requests = []
    fixture.run(exe, pi_profile=True, tools_ask=explicit, inspect_request=requests.append)
    assert requests, "Synthetic Pi provider received no requests"
    for request in requests:
        functions = {tool["function"]["name"]: tool["function"] for tool in request["tools"]}
        if explicit:
            assert set(functions) == {"ask"}, functions.keys()
        else:
            assert {"read", "bash", "edit", "write", "ask"} <= functions.keys(), functions.keys()
        schema = functions["ask"]["parameters"]
        assert "questions" in schema["required"], schema
        questions = schema["properties"]["questions"]
        assert questions["type"] == "array", questions
        assert {"id", "question", "options"} <= questions["items"]["properties"].keys(), questions
    print("PASS Pi-profile ask schema and answers with", "--tools ask" if explicit else "default tools")


if __name__ == "__main__":
    for explicit in (False, True):
        exercise(str(Path(sys.argv[1]).resolve()), explicit)
