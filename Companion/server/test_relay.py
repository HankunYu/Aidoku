import gzip
import http.client
import json
import threading
import unittest

import relay

TOKEN = "t" * 32


class RelayTests(unittest.TestCase):
    def setUp(self):
        self.store = relay.Store(":memory:")
        self.server = relay.RelayServer(("127.0.0.1", 0), self.store, TOKEN)
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.store.close()

    def call(self, method, path, body=None, token=TOKEN, headers=None, raw=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        connection.request(method, path, data, {"Authorization": f"Bearer {token}", **(headers or {})})
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()
        return response.status, payload

    def add(self, key="k1", kind="add"):
        return self.call("POST", "/v1/operations", {
            "type": kind, "sourceKey": "zh.test", "mangaKey": key, "title": "标题", "categories": ["在追"],
        })

    def test_rejects_wrong_token(self):
        for method, path in (("GET", "/v1/snapshot"), ("PUT", "/v1/snapshot"), ("POST", "/v1/operations")):
            self.assertEqual(self.call(method, path, {}, token="nope")[0], 401)

    def test_snapshot_round_trip_including_gzip(self):
        self.assertEqual(self.call("GET", "/v1/snapshot")[0], 404)
        self.assertEqual(self.call("PUT", "/v1/snapshot", {"schema": 1, "library": ["甲"]})[0], 200)
        self.assertEqual(self.call("GET", "/v1/snapshot")[1]["snapshot"]["library"], ["甲"])
        packed = gzip.compress(json.dumps({"schema": 1, "library": ["乙"]}).encode())
        self.assertEqual(self.call("PUT", "/v1/snapshot", raw=packed, headers={"Content-Encoding": "gzip"})[0], 200)
        self.assertEqual(self.call("GET", "/v1/snapshot")[1]["snapshot"]["library"], ["乙"])

    def test_rejects_bad_bodies(self):
        self.assertEqual(self.call("PUT", "/v1/snapshot", {"schema": 2})[0], 400)
        self.assertEqual(self.call("PUT", "/v1/snapshot", raw=b"{")[0], 400)
        bomb = gzip.compress(b" " * (relay.MAX_BODY + 10))
        self.assertEqual(self.call("PUT", "/v1/snapshot", raw=bomb, headers={"Content-Encoding": "gzip"})[0], 413)
        self.assertEqual(self.call("POST", "/v1/operations", {"type": "wipe"})[0], 400)

    def test_operation_lifecycle(self):
        status, operation = self.add()
        self.assertEqual((status, operation["status"], operation["categories"]), (201, "pending", ["在追"]))
        self.assertEqual(self.add()[0], 200)  # queued twice, stored once
        self.assertEqual(len(self.call("GET", "/v1/operations?status=pending")[1]["operations"]), 1)
        path = f"/v1/operations/{operation['id']}/result"
        self.assertEqual(self.call("POST", path, {"status": "failed", "message": "x"})[1]["message"], "x")
        self.assertEqual(self.call("POST", path, {"status": "failed"})[0], 200)
        self.assertEqual(self.call("POST", path, {"status": "done"})[0], 409)
        self.assertEqual(self.call("GET", "/v1/operations?status=pending")[1]["operations"], [])
        self.assertEqual(self.add()[0], 201)  # can be queued again after it failed

    def test_cancel(self):
        operation = self.add()[1]
        self.assertEqual(self.call("DELETE", f"/v1/operations/{operation['id']}")[1]["status"], "cancelled")
        self.assertEqual(self.call("DELETE", "/v1/operations/" + "0" * 32)[0], 404)

    def test_finished_operations_are_trimmed(self):
        for index in range(relay.KEEP_FINISHED + 5):
            operation, _ = self.store.add_operation("add", "s", str(index), "t", [])
            self.store.finish_operation(operation["id"], "done")
        self.assertEqual(len(self.store.list_operations()), relay.KEEP_FINISHED)


if __name__ == "__main__":
    unittest.main()
