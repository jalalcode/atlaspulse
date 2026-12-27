"""python3 -m unittest discover backend/scripts  (بيانات وهمية، دون اتصال بالخدمة)"""
import contextlib
import io
import unittest
from datetime import date

import check_api_football as c

TODAY = date(2026, 12, 27)


def fake_get(rating="7.5", minutes=900, plan_error=False):
    def get(path, **params):
        if path == "status":
            return {"subscription": {"plan": "Free"}, "requests": {"current": 1, "limit_day": 100}}
        if path == "players/profiles":
            first = {last: first for first, last in c.PLAYERS}[params["search"]]
            return [{"player": {"id": 1, "firstname": "Other", "nationality": "Morocco"}},
                    {"player": {"id": 2, "firstname": first, "nationality": "Morocco"}}]
        if path == "players":
            assert params["id"] == 2
            if plan_error:
                return c.check_errors({"errors": {"plan": "no access to this season"}, "response": []})
            return [{"statistics": [{"team": {"id": 5, "name": "T"}, "league": {"name": "L"},
                                     "games": {"minutes": minutes, "rating": rating}}]}]
        if path == "fixtures":
            return [{"fixture": {"id": i, "date": d}, "teams": {"home": {"name": "A"}, "away": {"name": "B"}}}
                    for i, d in ((8, "2026-12-01T20:00"), (9, "2026-12-20T20:00"))]
        assert path == "fixtures/players" and params["fixture"] == 9
        return [{"players": [{"statistics": [{"games": {"minutes": 90, "rating": rating}}]}]}]
    return get


class Tests(unittest.TestCase):
    def run_check(self, **kwargs):
        with contextlib.redirect_stdout(io.StringIO()):
            return c.run(fake_get(**kwargs), 2026, TODAY)

    def test_available(self):
        self.assertEqual(self.run_check(), 0)

    def test_missing_ratings_is_inconclusive(self):
        self.assertEqual(self.run_check(rating=None), 2)

    def test_no_minutes_is_inconclusive(self):
        self.assertEqual(self.run_check(minutes=None), 2)

    def test_plan_block(self):
        with self.assertRaises(c.PlanError):
            self.run_check(plan_error=True)

    def test_other_errors_are_not_plan_errors(self):
        with self.assertRaises(c.ApiError):
            c.check_errors({"errors": {"token": "bad key"}, "response": []})

    def test_season(self):
        self.assertEqual(c.current_season(TODAY), 2026)
        self.assertEqual(c.current_season(date(2027, 3, 1)), 2026)


if __name__ == "__main__":
    unittest.main()
