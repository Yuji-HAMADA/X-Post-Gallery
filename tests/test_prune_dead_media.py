import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))

import prune_dead_media as pdm


class _DummyResp:
    def __init__(self, status_code, text="", json_data=None):
        self.status_code = status_code
        self.text = text
        self._json = json_data

    def json(self):
        return self._json


class _DummySession:
    def __init__(self, head_map=None, get_resp=None):
        self.head_map = head_map or {}
        self.get_resp = get_resp

    def head(self, url, timeout=10, allow_redirects=True):
        code = self.head_map.get(url, 404)
        return _DummyResp(code)

    def get(self, url, params=None, timeout=10):
        return self.get_resp


class TestPruneDeadMedia(unittest.TestCase):
    def test_classify_syndication_tombstone(self):
        self.assertEqual(
            pdm.classify_syndication_tombstone({
                "__typename": "TweetTombstone",
                "tombstone": {"text": {"text": "This post is from a suspended account. Learn more"}},
            }),
            "suspended",
        )
        self.assertEqual(
            pdm.classify_syndication_tombstone({
                "__typename": "TweetTombstone",
                "tombstone": {"text": {"text": "This post was deleted by the post author. Learn more"}},
            }),
            "deleted",
        )
        self.assertEqual(
            pdm.classify_syndication_tombstone({
                "__typename": "TweetTombstone",
                "tombstone": {"text": {"text": "You’re unable to view this post because this account owner limits who can view their posts."}},
            }),
            "protected",
        )
        self.assertEqual(
            pdm.classify_syndication_tombstone({
                "__typename": "TweetTombstone",
                "tombstone": {"text": {"text": "This post violated the X Rules. Learn more"}},
            }),
            "violated",
        )
        self.assertEqual(pdm.classify_syndication_tombstone({"__typename": "Tweet"}), "tweet")

    def test_decide_prune_action_protects_suspended_and_403_and_transient(self):
        self.assertEqual(pdm.decide_prune_action("alive"), (False, "alive"))
        self.assertEqual(pdm.decide_prune_action("forbidden"), (False, "kept_http_403"))
        self.assertEqual(pdm.decide_prune_action("transient"), (False, "kept_transient_error"))
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="suspended"),
            (False, "kept_suspended"),
        )
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="protected", include_protected=False),
            (False, "kept_protected"),
        )
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="protected", include_protected=True),
            (True, "dead_protected"),
        )
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="error"),
            (False, "kept_unverified"),
        )
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="deleted"),
            (True, "dead_deleted"),
        )
        self.assertEqual(
            pdm.decide_prune_action("dead", syndication_state="violated"),
            (True, "dead_violated"),
        )

    def test_probe_post_media_alive_if_any_image_survives(self):
        u1 = "https://pbs.twimg.com/media/A?format=jpg&name=orig"
        u2 = "https://pbs.twimg.com/media/B?format=jpg&name=orig"
        sess = _DummySession(head_map={
            pdm.to_fast_thumbnail_url(u1): 404,
            u1: 404,
            pdm.to_fast_thumbnail_url(u2): 200,
        })
        self.assertEqual(pdm.probe_post_media(sess, [u1, u2]), ("alive", 200))

    def test_probe_post_media_returns_forbidden_on_403(self):
        u1 = "https://pbs.twimg.com/media/SUSP?format=jpg&name=orig"
        sess = _DummySession(head_map={
            pdm.to_fast_thumbnail_url(u1): 403,
            u1: 403,
        })
        self.assertEqual(pdm.probe_post_media(sess, [u1]), ("forbidden", 403))


if __name__ == "__main__":
    unittest.main()
