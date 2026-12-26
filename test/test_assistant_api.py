import json
import threading
import time
import unittest
from http.client import HTTPConnection
from unittest.mock import patch

import assistant_api


class AssistantAPITests(unittest.TestCase):
    def setUp(self) -> None:
        self.token = "test-token-with-more-than-thirty-two-characters"
        self.server = assistant_api._AssistantHTTPServer(("127.0.0.1", 0), self.token)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self._stop_server)
        self.port = self.server.server_address[1]

    def _stop_server(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def _request(
        self,
        method: str,
        path: str,
        body: dict[str, object] | None = None,
        *,
        token: str | None = None,
        origin: str | None = None,
    ) -> tuple[int, dict[str, object]]:
        connection = HTTPConnection("127.0.0.1", self.port)
        headers = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        if origin is not None:
            headers["Origin"] = origin
        encoded = json.dumps(body).encode() if body is not None else None
        if encoded is not None:
            headers["Content-Type"] = "application/json"
        connection.request(method, path, body=encoded, headers=headers)
        response = connection.getresponse()
        result = json.loads(response.read())
        connection.close()
        return response.status, result

    def test_requires_bearer_token_for_health(self) -> None:
        status, _ = self._request("GET", "/health")
        self.assertEqual(status, 401)

        status, payload = self._request(
            "GET", "/health", token=self.token
        )
        self.assertEqual(status, 200)
        self.assertEqual(payload, {"status": "ok"})

    def test_rejects_cross_origin_requests(self) -> None:
        status, _ = self._request(
            "POST", "/sessions", {}, token=self.token, origin="https://example.com"
        )
        self.assertEqual(status, 403)

    def test_creates_session_and_preserves_chat_context(self) -> None:
        with patch.object(assistant_api.assistant, "build_system_prompt", return_value="system"):
            status, payload = self._request(
                "POST", "/sessions", {}, token=self.token
            )
        self.assertEqual(status, 201)
        session_id = payload["session_id"]

        with patch.object(
            assistant_api.assistant,
            "run_assistant",
            side_effect=lambda history, tool_context: (
                history.append({"role": "assistant", "content": "Hello."}) or "Hello."
            ),
        ) as run_assistant:
            # First message — submit job, then poll.
            status, first_accepted = self._request(
                "POST",
                f"/sessions/{session_id}/messages",
                {"text": "Hi"},
                token=self.token,
            )
            self.assertEqual(status, 202)
            first_job_id = first_accepted["job_id"]
            first_response = self._poll_job(first_job_id)

            # Second message.
            status, second_accepted = self._request(
                "POST",
                f"/sessions/{session_id}/messages",
                {"text": "Another turn"},
                token=self.token,
            )
            self.assertEqual(status, 202)
            second_job_id = second_accepted["job_id"]
            second_response = self._poll_job(second_job_id)

        self.assertEqual(first_response["status"], "done")
        self.assertEqual(first_response["result"], "Hello.")
        self.assertEqual(second_response["status"], "done")
        self.assertEqual(second_response["result"], "Hello.")
        history = run_assistant.call_args.args[0]
        context = run_assistant.call_args.kwargs["tool_context"]
        self.assertEqual(history[0]["content"], "system")
        self.assertEqual(
            [message["content"] for message in history[1:]],
            ["Hi", "Hello.", "Another turn", "Hello."],
        )
        self.assertIs(context, self.server.sessions[session_id].tool_context)

    def test_rolls_back_partial_history_when_assistant_fails(self) -> None:
        with patch.object(assistant_api.assistant, "build_system_prompt", return_value="system"):
            _, payload = self._request("POST", "/sessions", {}, token=self.token)
        session_id = payload["session_id"]

        def fail_after_mutating(history: list[dict[str, object]], **_: object) -> str:
            history.append({"role": "assistant", "content": "partial"})
            raise RuntimeError("model unavailable")

        with patch.object(
            assistant_api.assistant, "run_assistant", side_effect=fail_after_mutating
        ):
            status, accepted = self._request(
                "POST",
                f"/sessions/{session_id}/messages",
                {"text": "Hi"},
                token=self.token,
            )
            self.assertEqual(status, 202)
            job_id = accepted["job_id"]
            response = self._poll_job(job_id)

        self.assertEqual(response["status"], "error")
        self.assertIn("model unavailable", response["error"])
        self.assertEqual(
            self.server.sessions[session_id].history,
            [{"role": "system", "content": "system"}],
        )

    def _poll_job(
        self,
        job_id: str,
        *,
        token: str | None = None,
        timeout: float = 10.0,
    ) -> dict[str, object]:
        """Poll GET /jobs/{job_id} until it reaches a terminal status."""
        import time
        deadline = time.time() + timeout
        while time.time() < deadline:
            status, payload = self._request(
                "GET", f"/jobs/{job_id}", token=token or self.token
            )
            if status == 200 and payload.get("status") in ("done", "error"):
                return payload
            time.sleep(0.05)
        raise AssertionError(f"Job {job_id} did not finish within {timeout}s")

    def test_rejects_invalid_message_and_unknown_session(self) -> None:
        status, _ = self._request(
            "POST", "/sessions/missing/messages", {"text": "Hi"}, token=self.token
        )
        self.assertEqual(status, 404)

        status, _ = self._request(
            "POST", "/sessions/missing/messages", {"text": " "}, token=self.token
        )
        self.assertEqual(status, 400)


if __name__ == "__main__":
    unittest.main()
