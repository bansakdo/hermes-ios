"""The log-to-card reduction, from event lists like the ones core writes."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app import room_model as model  # noqa: E402
from tests.fake_rooms import MEMBERS, T0, Log, approval, driver_status, task  # noqa: E402


def row(client_id="c1", kind="user", card="t1", state="sent", event_id=None, **over):
    return {"id": 1, "client_id": client_id, "kind": kind, "card_id": card, "state": state, "text": "글",
            "to_member": None, "event_id": event_id or client_id, "new_card": 0, "lead_member_id": None,
            "discussion_id": None, "automatic": 0, "after_seq": 0, "created_at": T0, **over}


class CardsBase(unittest.TestCase):
    def setUp(self):
        self.log = Log()
        self.outbox = []

    def cards(self, **over):
        log = model.RoomLog(MEMBERS)
        log.feed(self.log.events, self.outbox)
        return log.cards(**{"status": driver_status(), "status_seq": len(self.log.events), "default_lead": "m-alpha",
                            "outbox": self.outbox, "now": T0, **over})

    def card(self, **over):
        (card,) = self.cards(**over)
        return card

    def view(self, **over):
        return self.card(**over).view

    def ask_conclusion(self, thread="t1", event_id="conclude:x"):
        """A conclusion request in the log, asked of alpha."""
        self.outbox.append(row(event_id, "conclude", thread, event_id=event_id, lead_member_id="m-alpha"))
        return self.log.user("@alpha 결론", thread, client_event_id=event_id)


class StateTest(CardsBase):
    def test_collecting_then_opinions(self):
        q = self.log.user("배포할까요?")
        view = self.view()
        self.assertEqual((view["state"], view["question"]["text"], view["question"]["client_id"]),
                         ("collecting", "배포할까요?", None))
        self.assertEqual([m["state"] for m in view["members"]], ["waiting"] * 3)
        self.assertEqual(view["actions"], {"conclude": False, "continue": False, "stop": True})
        self.log.say(q, "beta", "**반대**입니다. 이유는 둘. @alpha 확인 부탁")
        view = self.view()
        self.assertEqual([(m["state"], m["line"]) for m in view["members"]],
                         [("waiting", None), ("done", "반대입니다."), ("waiting", None)])
        self.assertEqual((view["opinion_count"], view["opinions"][0]["to"]), (1, ["m-alpha"]))
        self.assertIsNotNone(view["members"][1]["since"])

    def test_writing_and_slow_come_from_the_driver(self):
        self.log.user()
        live = {"member_id": "m-alpha", "status": "running", "thread_id": "t1", "started_at": T0, "progress_at": T0}
        status = driver_status(member_activity=[live, {"member_id": "m-beta", "status": "queued", "thread_id": "t1"}])
        for now, state in ((T0 + 120, "writing"), (T0 + 121, "slow")):
            states = [m["state"] for m in self.view(status=status, now=now)["members"]]
            self.assertEqual(states, [state, "waiting", "waiting"])

    def test_only_addressed_members_are_waited_for(self):
        self.log.user("@beta 어때요?")
        self.assertEqual([m["member_id"] for m in self.view()["members"]], ["m-beta"])
        self.log.user("@all 어때요?", "t2")
        self.assertEqual(len(self.cards()[1].view["members"]), 3)

    def test_a_single_opinion_is_an_answer(self):
        q = self.log.user("@beta 몇 시?")
        said = self.log.say(q, "beta", "세 시. 회의실 둘.")
        self.log.end(q)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["answer"]["seq"], card.view["conclusion"]),
                         ("answer", said["seq"], None))
        self.assertIsNone(card.auto)
        self.assertFalse(card.view["actions"]["conclude"])
        self.assertEqual([(n.kind, n.seq) for n in card.notices], [("answer", said["seq"])])
        self.assertEqual(model.status_view([card]), {"state": "answer", "text": "세 시.", "member_id": None,
                                                     "reason": None, "card_id": "t1"})

    def test_reasons_without_a_conclusion(self):
        for status, reason, want in (("bounded", "max_rounds", "max_rounds"), ("settled", "settled", "no_opinions")):
            self.setUp()
            q = self.log.user()
            self.log.pass_(q, "alpha")
            self.log.end(q, status, reason)
            view = self.view()
            self.assertEqual((view["state"], view["reason"]), ("no_conclusion", want))
        self.setUp()
        self.log.user()
        self.log.stop()
        view = self.view()
        self.assertEqual((view["state"], view["reason"]), ("no_conclusion", "stopped"))

    def test_stopping_until_the_driver_is_idle(self):
        self.log.user()
        self.log.stop()
        busy = driver_status(member_activity=[{"member_id": "m-alpha", "status": "stopping", "thread_id": "t1"}])
        view = self.view(status=busy)
        self.assertEqual((view["state"], view["actions"]["stop"]), ("stopping", False))

    def test_failures(self):
        q = self.log.user()
        self.log.fail(q, "alpha", "provider_quota_limit")
        self.log.fail(q, "beta")
        view = self.view()
        self.assertEqual([(m["state"], m["failure"]) for m in view["members"]],
                         [("failed", "usage_limit"), ("failed", "error"), ("waiting", None)])
        self.assertEqual((view["failed_count"], view["opinion_count"]), (2, 0))

    def test_unknown_events_change_nothing(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        before = self.view()
        self.log.add("room.renamed", {"name": "x"})
        self.log.add("something.new", {"discussion_event_id": "nowhere"})
        self.assertEqual(self.view(), before)


class AutoConclusionTest(CardsBase):
    def test_due_after_two_distinct_opinions(self):
        q = self.log.discuss(("alpha", "찬성"), ("beta", "반대"))
        self.assertEqual(self.card().auto, (q["event_id"], len(self.log.events)))

    def test_two_opinions_of_one_member_do_not_count(self):
        q = self.log.user()
        self.log.say(q, "alpha", "하나")
        self.log.say(q, "alpha", "둘", round_index=1)
        self.log.end(q)
        self.assertIsNone(self.card().auto)

    def test_passes_and_failures_do_not_count(self):
        q = self.log.user()
        self.log.say(q, "alpha", "하나")
        self.log.pass_(q, "beta")
        self.log.fail(q, "gamma")
        self.log.end(q)
        self.assertIsNone(self.card().auto)

    def test_not_for_bounded_or_stopped(self):
        q = self.log.discuss(("alpha", "a"), ("beta", "b"), status="bounded", reason="max_rounds")
        self.assertIsNone(self.card().auto)
        self.assertTrue(self.card().view["actions"]["conclude"])  # by hand it can be asked for
        self.setUp()
        q = self.log.user()
        self.log.say(q, "alpha")
        self.log.say(q, "beta")
        self.log.stop()
        self.assertIsNone(self.card().auto)

    def test_not_while_something_waits(self):
        q = self.log.user()
        self.log.say(q, "alpha")
        self.log.say(q, "beta")
        self.log.defer(q, "gamma")
        self.log.end(q)
        self.assertIsNone(self.card().auto)  # deferred
        self.setUp()
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.assertIsNone(self.card(status=driver_status(pending_actions=[approval()])).auto)
        self.assertIsNone(self.card(status=driver_status([task()])).auto)
        self.outbox = [row(state="queued")]
        self.assertIsNone(self.card().auto)

    def test_not_for_the_conclusion_requests_own_discussion(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        c = self.ask_conclusion()
        self.log.say(c, "alpha", "진행")
        self.log.say(c, "beta", "덧붙임", round_index=1)
        self.log.say(c, "gamma", "덧붙임", round_index=1)
        self.log.end(c)
        self.assertIsNone(self.card().auto)

    def test_only_opinions_since_the_last_conclusion_count(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        c = self.ask_conclusion()
        self.log.say(c, "alpha", "진행")
        self.log.end(c)
        q = self.log.user("다시")
        self.log.say(q, "beta", "하나")
        self.log.end(q)
        self.assertIsNone(self.card().auto)
        q = self.log.discuss(("beta", "b"), ("gamma", "c"), text="또")
        self.assertEqual(self.card().auto[0], q["event_id"])


class ConclusionTest(CardsBase):
    def setUp(self):
        super().setUp()
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.request = self.ask_conclusion()

    def test_accepted_once_the_leads_first_reply_settles(self):
        view = self.view()
        self.assertEqual(view["state"], "concluding")
        self.assertEqual(view["members"][0]["state"], "concluding")
        said = self.log.say(self.request, "alpha", "진행합니다. 반대는 하나.", settle=False)
        self.assertIsNone(self.view()["conclusion"])
        self.log.settle(self.request, "alpha", said)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["conclusion"]["seq"]), ("conclusion", said["seq"]))
        self.assertEqual(card.view["opinion_count"], 2)  # the conclusion is no opinion
        self.assertEqual([n.kind for n in card.notices], ["conclusion"])
        self.assertEqual(model.status_view([card])["text"], "진행합니다.")

    def test_another_member_or_a_later_round_is_not_the_conclusion(self):
        self.log.say(self.request, "beta", "제가 정리")
        self.log.say(self.request, "alpha", "나중 말", round_index=1)
        self.assertIsNone(self.view()["conclusion"])
        self.assertEqual(self.view()["opinion_count"], 4)

    def test_a_failing_lead_leaves_no_conclusion(self):
        self.log.fail(self.request, "alpha")
        end = self.log.end(self.request)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["reason"]), ("no_conclusion", "lead_failed"))
        self.assertTrue(card.view["actions"]["conclude"])
        self.assertEqual([(n.kind, n.seq) for n in card.notices], [("no_conclusion", end["seq"])])

    def test_a_new_reply_keeps_the_old_conclusion_shown(self):
        self.log.say(self.request, "alpha", "진행")
        self.log.end(self.request)
        self.log.user("그래도?")
        view = self.view()
        self.assertEqual((view["state"], view["conclusion"]["text"], view["replies"][0]["text"]),
                         ("collecting", "진행", "그래도?"))


class ContinueTest(CardsBase):
    def pause(self):
        return self.log.discuss(("alpha", "a"), ("beta", "b"), status="bounded", reason="max_rounds")

    def test_paused_then_continued(self):
        q = self.pause()
        card = self.card()
        self.assertEqual((card.continue_error, card.continue_id, card.view["continues_left"]),
                         (None, q["event_id"], 5))
        self.assertTrue(card.view["actions"]["continue"])
        self.log.resume(q)
        card = self.card()
        self.assertEqual((card.view["state"], card.continue_error, card.view["continues_left"]),
                         ("collecting", "not_paused", 4))

    def test_settling_at_once_notes_no_more_opinions_and_asks_for_a_conclusion(self):
        q = self.pause()
        self.log.resume(q)
        self.log.end(q)
        card = self.card()
        self.assertEqual(card.view["note"], "no_more_opinions")
        self.assertEqual(card.auto, (q["event_id"], len(self.log.events)))

    def test_no_note_when_continuing_brought_opinions(self):
        q = self.pause()
        self.log.resume(q)
        self.log.say(q, "gamma", "새 의견", round_index=3)
        self.log.end(q)
        self.assertIsNone(self.view()["note"])

    def test_used_up(self):
        q = self.pause()
        self.log.resume(q)
        self.log.end(q, "bounded", "max_rounds")
        card = self.card(status=driver_status(max_continues=1))
        self.assertEqual((card.continue_error, card.view["actions"]["continue"]), ("used_up", False))

    def test_superseded_by_a_message_or_a_stop(self):
        self.pause()
        self.log.stop()
        self.assertEqual(self.card().continue_error, "superseded")
        self.setUp()
        self.pause()
        self.log.user("다른 말")
        self.assertEqual(self.card().continue_error, "superseded")
        self.setUp()
        self.pause()
        self.outbox = [row(state="queued")]
        self.assertEqual(self.card().continue_error, "superseded")


class AskTest(CardsBase):
    def test_find_ask(self):
        for text, want in (("@user 예산은 얼마인가요?", "예산은 얼마인가요?"), ("확인. @User: 언제요?", "언제요?"),
                           ("@user\n언제요?", "언제요?")):
            self.assertEqual(model.find_ask(text), want, text)
        for text in ("> @user 언제요?", "`@user 언제요?`", "```\n@user 언제요?\n```", "~~~\n@user x\n~~~",
                     "a@user 언제", "@username 언제", "(@user 언제)", "질문 없음"):
            self.assertIsNone(model.find_ask(text), text)

    def test_question_until_the_owner_replies(self):
        q = self.log.user()
        said = self.log.say(q, "beta", "의견입니다.\n@user 예산은?")
        self.log.end(q)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["ask"]),
                         ("question", {"seq": said["seq"], "member_id": "m-beta", "text": "예산은?"}))
        self.assertEqual(model.status_view([card])["member_id"], "m-beta")
        self.assertEqual([n.kind for n in card.notices], ["ask"])
        self.log.user("백만")
        self.assertIsNone(self.view()["ask"])


class DriverOnlyTest(CardsBase):
    def test_approvals_exist_only_in_the_state(self):
        q = self.log.user()
        self.assertIsNone(self.view()["approval"])
        status = driver_status(pending_actions=[approval()], member_activity=[
            {"member_id": "m-beta", "status": "running", "thread_id": "t1", "started_at": T0}])
        view = self.view(status=status)
        self.assertEqual(view["state"], "approval")
        self.assertEqual(view["approval"], {"member_id": "m-beta", "task_id": "task1", "execution_generation": 1,
                                            "request_id": "r1", "command": "rm build", "description": "파일 삭제"})
        self.assertIsNone(self.view()["approval"])  # gone from the state: gone from the card
        self.assertEqual(q["seq"], 1)

    def test_uncertain_work_goes_to_the_open_card(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.log.user("다음", "t2")
        first, second = self.cards(status=driver_status([task()]))
        self.assertEqual(first.view["uncertain"], [])
        self.assertEqual((second.view["state"], second.view["uncertain"]),
                         ("uncertain", [self.item("unknown", "discard")]))
        self.assertEqual(model.status_view([first, second])["state"], "uncertain")

    @staticmethod
    def item(kind, *actions, member="m-beta", task_id="task1"):
        return {"member_id": member, "task_id": task_id, "execution_generation": 1, "kind": kind,
                "actions": list(actions)}

    def test_deferred_work_is_shown_without_holding_the_card(self):
        q = self.log.user()
        self.log.defer(q, "beta")
        status = driver_status([task("deferred")])
        view = self.view(status=status)
        self.assertEqual((view["state"], view["uncertain"], view["members"][1]["state"]),
                         ("collecting", [self.item("deferred", "retry")], "deferred"))
        self.log.say(q, "alpha", "하나")
        self.log.say(q, "gamma", "둘")
        self.log.end(q)
        card = self.card(status=status)
        self.assertEqual((card.view["state"], card.view["reason"], card.open), ("no_conclusion", "deferred", False))
        self.assertEqual(card.view["uncertain"], [self.item("deferred", "retry")])
        self.assertTrue(card.view["actions"]["conclude"])
        self.assertFalse(card.view["actions"]["stop"])
        self.assertEqual([(n.kind, n.reason) for n in card.notices], [("no_conclusion", "deferred")])

    def test_a_remote_members_deferred_work_is_one_item_with_both_actions(self):
        self.log.user()
        self.assertEqual(self.view(status=driver_status([task("deferred", peer=True)]))["uncertain"],
                         [self.item("deferred", "retry", "discard")])
        view = self.view(status=driver_status([task(peer=True)]))  # core offers nothing: only that gateway can tell
        self.assertEqual((view["state"], view["uncertain"]), ("collecting", []))

    def test_members_that_were_never_woken(self):
        self.log.user()
        view = self.view(status=driver_status([task("deferred")], stalled="r1"))
        self.assertEqual(view["state"], "uncertain")
        self.assertEqual(view["uncertain"], [self.item("prepare", "retry", member="m-alpha", task_id="prepare:r1"),
                                             self.item("deferred", "retry")])

    def test_a_retried_answer_is_work_again(self):
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "alpha", "하나")
        self.log.say(q, "gamma", "둘")
        self.log.end(q)
        card = self.card(status=driver_status([task("running", generation=2)]))
        self.assertEqual((card.view["state"], card.open, card.view["members"][1]["state"]),
                         ("collecting", True, "writing"))
        self.assertIsNone(card.auto)
        self.log.say(q, "beta", "셋")
        card = self.card()
        self.assertEqual((card.auto[0], card.view["opinion_count"]), (q["event_id"], 3))

    def test_one_answer_and_a_deferred_one(self):
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "alpha", "하나")
        self.log.end(q)
        view = self.view(status=driver_status([task("deferred")]))
        self.assertEqual((view["state"], len(view["uncertain"])), ("answer", 1))

    def test_a_deferred_lead_can_still_conclude(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        c = self.ask_conclusion()
        self.log.defer(c, "alpha")
        self.log.end(c)
        self.assertEqual((self.view()["state"], self.view()["reason"]), ("no_conclusion", "deferred"))
        self.log.say(c, "alpha", "진행")
        self.assertEqual(self.view()["conclusion"]["text"], "진행")


class NoConclusionTest(CardsBase):
    """An ended discussion without a conclusion always says why."""

    def refuse(self, q, request_id=1):
        self.outbox.append(row("conclude:y", "conclude", state="refused", discussion_id=q["event_id"], id=request_id,
                               after_seq=len(self.log.events)))

    def test_a_refused_request(self):
        q = self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.refuse(q)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["reason"], card.view["actions"]["conclude"]),
                         ("no_conclusion", "conclude_failed", True))
        self.assertEqual([(n.kind, n.reason) for n in card.notices], [("no_conclusion", "conclude_failed")])

    def test_a_refused_request_after_a_pause_is_its_own_notice(self):
        q = self.log.discuss(("alpha", "a"), ("beta", "b"), status="bounded", reason="max_rounds")
        (before,) = self.card().notices
        self.refuse(q)
        (after,) = self.card().notices
        self.assertEqual((before.reason, after.reason), ("max_rounds", "conclude_failed"))
        self.assertNotEqual(before.key, after.key)

    def test_what_came_after_the_refused_request_counts(self):
        q = self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.refuse(q)
        c = self.ask_conclusion()
        self.outbox[-1]["id"] = 2
        self.log.fail(c, "alpha")
        self.log.end(c)
        self.assertEqual(self.view()["reason"], "lead_failed")
        self.log.discuss(("beta", "b"), ("gamma", "c"), text="다시")
        self.assertNotEqual(self.view()["reason"], "conclude_failed")

    def test_a_new_opinion_after_a_refused_request(self):
        q = self.log.user()
        self.log.defer(q, "gamma")
        self.log.say(q, "alpha", "a")
        self.log.say(q, "beta", "b")
        self.log.end(q)
        self.refuse(q)
        self.assertEqual(self.view()["reason"], "conclude_failed")
        self.log.fail(q, "gamma")  # no opinion: the refusal is still the last word
        card = self.card()
        self.assertEqual((card.view["reason"], card.auto), ("conclude_failed", None))
        self.log.say(q, "gamma", "c")
        card = self.card()
        self.assertEqual((card.auto[0], card.notices), (q["event_id"], []))
        card = self.card(modes={"t1": "members"})
        self.assertEqual((card.view["reason"], card.auto), ("not_called", None))

    def test_a_members_conclusion_after_a_refused_request(self):
        q = self.log.user()
        self.log.defer(q, "alpha")
        self.log.say(q, "beta", "@alpha 결론")
        self.log.end(q)
        self.refuse(q)
        self.log.say(q, "alpha", "늦은 결론", 1)
        view = self.view(modes={"t1": "members"})
        self.assertEqual((view["state"], view["conclusion"]["text"]), ("conclusion", "늦은 결론"))

    def concluded(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        c = self.ask_conclusion()
        self.log.say(c, "alpha", "진행")
        self.log.end(c)

    def expect_open_again(self, reason):
        card = self.card()
        self.assertEqual((card.view["state"], card.view["reason"], card.view["actions"]["conclude"]),
                         ("no_conclusion", reason, True))
        self.assertEqual(card.view["conclusion"]["text"], "진행")  # the older one stays to be read
        self.assertEqual([(n.kind, n.reason) for n in card.notices], [("no_conclusion", reason)])

    def test_a_held_answer_after_an_older_conclusion(self):
        self.concluded()
        q = self.log.user("다시")
        self.log.defer(q, "alpha")
        self.log.say(q, "beta", "하나")
        self.assertEqual(self.view()["state"], "collecting")
        self.log.end(q)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["answer"]["text"], [n.kind for n in card.notices]),
                         ("answer", "하나", ["answer"]))
        self.log.say(q, "gamma", "둘")
        self.expect_open_again("deferred")

    def test_a_refused_request_after_an_older_conclusion(self):
        self.concluded()
        q = self.log.discuss(("beta", "b"), ("gamma", "c"), text="다시")
        self.refuse(q, request_id=2)
        self.expect_open_again("conclude_failed")

    def test_a_held_lead_after_an_older_conclusion(self):
        self.concluded()
        self.log.discuss(("beta", "b"), ("gamma", "c"), text="다시")
        c = self.ask_conclusion(event_id="conclude:z")
        self.log.defer(c, "alpha")
        self.log.end(c)
        self.expect_open_again("deferred")
        self.log.say(c, "alpha", "보류")
        self.assertEqual((self.view()["state"], self.view()["conclusion"]["text"]), ("conclusion", "보류"))

    def test_nobody_was_asked(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))  # older than the app, so nothing is asked by itself
        self.assertEqual((self.view()["state"], self.view()["reason"]), ("no_conclusion", "not_called"))

    def test_a_stopped_discussion_is_no_news(self):
        q = self.log.user()
        self.log.say(q, "alpha")
        self.log.stop()
        card = self.card()
        self.assertEqual((card.view["state"], card.view["reason"], card.notices), ("no_conclusion", "stopped", []))


class LatestDiscussionTest(CardsBase):
    """A card tells how its latest discussion ended, whatever was concluded before it."""
    FAILED = ("no_conclusion", "lead_failed", ["no_conclusion"])

    def prior(self, way):
        q = self.log.user("처음")
        if way == "members":
            self.log.say(q, "beta", "@alpha 결론")
            self.log.say(q, "alpha", "예전 결론", 1)
            self.log.end(q)
            return
        self.log.say(q, "beta", "b")
        self.log.say(q, "alpha", "a")
        self.log.end(q)
        c = self.ask_conclusion(event_id="conclude:old")
        self.log.say(c, "alpha", "예전 결론")
        self.log.say(c, "beta", "덧붙임", 1)  # said to the conclusion: nothing of what follows
        self.log.end(c)

    def request(self, end):
        """Two opinions, then a request to the lead that goes as ``end`` says."""
        self.log.discuss(("beta", "b"), ("gamma", "c"), text="다시")
        c = self.ask_conclusion(event_id="conclude:new")
        self.outbox[-1]["id"] = 5
        end(c)
        self.log.end(c)

    def follow(self, *opinions, **end):
        return lambda: self.log.discuss(*opinions, text="다시", **end)

    def refused(self):
        q = self.follow(("beta", "b"), ("gamma", "c"))()
        self.outbox.append(row("conclude:new", "conclude", state="refused", discussion_id=q["event_id"], id=5,
                               after_seq=len(self.log.events)))

    def partly(self, *steps, stop=False):
        def run():
            q = self.log.user("다시")
            for step in steps:
                step(q)
            self.log.stop() if stop else self.log.end(q)
        return run

    def endings(self, way):
        """{ending: (how it comes about, (state, reason, notices))}"""
        log = self.log
        one, two = (("beta", "새 답"),), (("beta", "b"), ("gamma", "c"))
        rows = {
            "one opinion": (self.follow(*one), ("answer", None, ["answer"])),
            "one opinion, one held": (self.partly(lambda q: log.say(q, "beta", "새 답"), lambda q: log.defer(q, "gamma")),
                                      ("answer", None, ["answer"])),
            "one opinion, one failed": (self.partly(lambda q: log.say(q, "beta", "새 답"), lambda q: log.fail(q, "gamma")),
                                        ("answer", None, ["answer"])),
            "all passed": (self.partly(lambda q: log.pass_(q, "beta")), ("no_conclusion", "no_opinions", ["no_conclusion"])),
            "all failed": (self.partly(lambda q: log.fail(q, "beta")), ("no_conclusion", "no_opinions", ["no_conclusion"])),
            "all held": (self.partly(lambda q: log.defer(q, "beta"), lambda q: log.defer(q, "gamma")),
                         ("no_conclusion", "deferred", ["no_conclusion"])),
            "one held, one failed": (self.partly(lambda q: log.defer(q, "beta"), lambda q: log.fail(q, "gamma")),
                                     ("no_conclusion", "deferred", ["no_conclusion"])),
            "two, one held": (self.partly(lambda q: log.say(q, "beta", "b"), lambda q: log.say(q, "gamma", "c"),
                                          lambda q: log.defer(q, "alpha")),
                              ("no_conclusion", "deferred", ["no_conclusion"])),
            "round limit": (self.follow(*two, status="bounded", reason="max_rounds"),
                            ("no_conclusion", "max_rounds", ["no_conclusion"])),
            "message limit": (self.follow(*two, status="bounded", reason="max_messages"),
                              ("no_conclusion", "max_messages", ["no_conclusion"])),
            "round limit, one opinion": (self.follow(*one, status="bounded", reason="max_rounds"),
                                         ("no_conclusion", "max_rounds", ["no_conclusion"])),
            "stopped": (self.partly(lambda q: log.say(q, "beta", "b"), lambda q: log.say(q, "gamma", "c"), stop=True),
                        ("no_conclusion", "stopped", [])),
            "request answered": (lambda: self.request(lambda c: log.say(c, "alpha", "새 결론")),
                                 ("conclusion", None, ["conclusion"])),
            "request failed": (lambda: self.request(lambda c: log.fail(c, "alpha")), self.FAILED),
            "request passed over": (lambda: self.request(lambda c: log.pass_(c, "alpha")), self.FAILED),
            "request held": (lambda: self.request(lambda c: log.defer(c, "alpha")),
                             ("no_conclusion", "deferred", ["no_conclusion"])),
            "request refused": (self.refused, ("no_conclusion", "conclude_failed", ["no_conclusion"]))}
        if way == "members":
            rows |= {
                "lead not called": (self.follow(*two), ("no_conclusion", "not_called", ["no_conclusion"])),
                "lead called": (self.partly(lambda q: log.say(q, "beta", "@alpha 결론"),
                                            lambda q: log.say(q, "alpha", "새 결론", 1)),
                                ("conclusion", None, ["conclusion"])),
                "lead called and failed": (self.partly(
                    lambda q: log.say(q, "gamma", "c"), lambda q: log.say(q, "beta", "@alpha 결론"),
                    lambda q: log.fail(q, "alpha", round_index=1)), self.FAILED)}
        return rows

    def test_every_ending(self):
        for way in ("relay", "members"):
            for name in self.endings(way):
                for concluded in (False, True):
                    with self.subTest(way=way, ending=name, concluded=concluded):
                        self.setUp()
                        if concluded:
                            self.prior(way)
                        end, (state, reason, notices) = self.endings(way)[name]
                        end()
                        card = self.card(modes={"t1": way})
                        view = card.view
                        self.assertEqual((view["state"], view["reason"], [n.kind for n in card.notices]),
                                         (state, reason, notices))
                        new = state == "conclusion"
                        self.assertEqual(view["conclusion"] and view["conclusion"]["text"],
                                         "새 결론" if new else "예전 결론" if concluded else None)
                        self.assertEqual(view["answer"] and view["answer"]["text"], "새 답" if state == "answer" else None)
                        self.assertEqual(view["actions"]["continue"], reason in ("max_rounds", "max_messages"))
                        self.assertEqual(view["actions"]["stop"], False)
                        if reason in ("lead_failed", "deferred", "conclude_failed", "not_called"):
                            self.assertEqual(view["actions"]["conclude"], name not in ("all held", "one held, one failed"))
                        shown = model.status_view([card])
                        self.assertEqual((shown["state"], shown["reason"], shown["text"]),
                                         (state, reason, {"conclusion": "새 결론", "answer": "새 답"}.get(state)))
                        self.assertIsNone(card.auto)

    def test_two_new_opinions_ask_again(self):
        for concluded in (False, True):
            self.setUp()
            if concluded:
                self.prior("relay")
            q = self.follow(("beta", "b"), ("gamma", "c"))()
            card = self.card()
            self.assertEqual((card.auto[0], card.notices), (q["event_id"], []))

    def test_an_earlier_answer_is_not_the_latest_result(self):
        self.follow(("beta", "먼저"))()
        self.partly(lambda q: self.log.fail(q, "gamma"))()
        self.assertEqual((self.view()["state"], self.view()["reason"]), ("no_conclusion", "no_opinions"))

    def test_asking_again_without_new_words(self):
        self.prior("relay")
        c = self.ask_conclusion(event_id="conclude:again")
        self.log.fail(c, "alpha")
        self.log.end(c)
        card = self.card()
        self.assertEqual((card.view["state"], card.view["reason"], len(card.notices)), ("no_conclusion", "lead_failed", 1))
        self.assertEqual(card.view["conclusion"]["text"], "예전 결론")

    def test_what_an_older_discussion_held_does_not_hold_this_one(self):
        """Core cancels a late answer once there is a newer message in the thread."""
        self.partly(lambda q: self.log.defer(q, "alpha"))()
        q = self.follow(("beta", "b"), ("gamma", "c"))()
        self.assertEqual(self.card().auto[0], q["event_id"])

    def test_only_held_answers_after_a_lone_opinion_cannot_be_concluded(self):
        self.follow(("beta", "먼저"))()
        self.partly(lambda q: self.log.defer(q, "gamma"))()
        view = self.view()
        self.assertEqual((view["state"], view["reason"], view["actions"]["conclude"]),
                         ("no_conclusion", "deferred", False))

    def test_an_older_held_answer_cannot_be_retried(self):
        """Core would cancel it on publication: only what throws it away is left."""
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "alpha", "하나")
        self.log.end(q)
        held = {"task": f"{q['event_id']}:beta:0"}
        old = {"member_id": "m-beta", "task_id": held["task"], "execution_generation": 1, "kind": "deferred",
               "actions": ["discard"]}
        self.assertEqual(self.view(status=driver_status([task("deferred", **held)]))["uncertain"][0]["actions"], ["retry"])
        q2 = self.log.user("@gamma 다시")
        for ended in (False, True):
            if ended:
                self.log.say(q2, "gamma", "둘")
                self.log.end(q2)
            for peer, items in ((False, []), (True, [old])):
                card = self.card(status=driver_status([task("deferred", peer=peer, **held)]))
                self.assertEqual((card.view["uncertain"], card.open), (items, not ended))
        self.log.defer(q2, "alpha")  # the latest one's own can be
        now = task("deferred", "alpha", f"{q2['event_id']}:alpha:0")
        view = self.view(status=driver_status([task("deferred", **held), now]))
        self.assertEqual([(i["task_id"], i["actions"]) for i in view["uncertain"]], [(now["task_id"], ["retry"])])

    def test_an_older_held_answer_at_work_is_not_this_discussions(self):
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "gamma", "c")
        self.log.say(q, "alpha", "a")
        self.log.end(q)
        c = self.ask_conclusion()
        self.log.fail(c, "alpha")
        self.log.end(c)
        card = self.card(status=driver_status([task("running", task=f"{q['event_id']}:beta:0", generation=2)]))
        self.assertEqual((card.view["state"], card.view["reason"], card.open, card.view["actions"]["stop"]),
                         ("no_conclusion", "lead_failed", False, False))

    def test_a_refusal_from_before_going_on_is_past(self):
        q = self.follow(("beta", "b"), ("gamma", "c"), status="bounded", reason="max_rounds")()
        self.outbox.append(row("conclude:x", "conclude", state="refused", discussion_id=q["event_id"], id=5,
                               after_seq=len(self.log.events)))
        self.assertEqual(self.view()["reason"], "conclude_failed")
        self.log.resume(q)
        self.log.end(q, "bounded", "max_messages")
        card = self.card()
        self.assertEqual((card.view["reason"], card.notices[0].reason), ("max_messages", "max_messages"))


class OutboxTest(CardsBase):
    def test_an_unsent_question_is_a_card(self):
        self.outbox = [row(card="q1", state="queued", new_card=1)]
        view = self.view(online=False)
        self.assertEqual((view["card_id"], view["state"], view["question"]["client_id"]), ("q1", "collecting", "c1"))
        self.assertEqual(view["pending"], [{"client_id": "c1", "text": "글", "to": None,
                                            "state": "waiting_connection", "cancellable": True}])
        self.outbox[0]["state"] = "refused"
        view = self.view()
        self.assertEqual((view["state"], view["pending"][0]["state"]), ("no_conclusion", "refused"))

    def test_a_reply_waits_its_turn(self):
        self.log.user()
        self.outbox = [row(state="queued")]
        (pending,) = self.view()["pending"]
        self.assertEqual((pending["state"], pending["cancellable"]), ("waiting_turn", True))
        self.outbox[0]["state"] = "sending"
        (pending,) = self.view()["pending"]
        self.assertEqual((pending["state"], pending["cancellable"]), ("sending", False))

    def test_what_was_not_sent_can_be_taken_back(self):
        self.outbox = [row("c1", card="q1", state="sending", new_card=1), row("c2", card="q2", state="queued", new_card=1)]
        first, second = (c.view["pending"][0] for c in self.cards())
        self.assertEqual((first["state"], first["cancellable"]), ("sending", False))
        self.assertEqual((second["state"], second["cancellable"]), ("waiting_turn", True))  # behind the first
        self.outbox = self.outbox[1:]
        self.assertTrue(self.view()["pending"][0]["cancellable"])

    def test_a_logged_message_is_a_reply_with_its_own_words(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        self.log.user("@beta 글", client_event_id="c1")
        self.outbox = [row(to_member="m-beta")]
        view = self.view()
        self.assertEqual(view["pending"], [])
        self.assertEqual({k: view["replies"][0][k] for k in ("text", "to", "client_id")},
                         {"text": "글", "to": "m-beta", "client_id": "c1"})


class RoomTest(unittest.TestCase):
    def test_room_view(self):
        room = {"room_id": "r1", "name": "방", "created_at": T0, "updated_at": T0,
                "members": [MEMBERS[0], {**MEMBERS[1], "target": {"kind": "peer"}}]}
        view = model.room_view(room, lead="m-gone", can_edit=True, last_at=T0 + 5)
        self.assertEqual(view["lead_member_id"], "m-alpha")  # a lead who left: the first member
        self.assertEqual([(m["name"], m["profile"], m["is_lead"], m["remote"]) for m in view["members"]],
                         [("알파", "alpha", True, False), ("베타", None, False, True)])
        self.assertEqual(view["updated_at"], model.iso(T0 + 5))

    def test_idle(self):
        self.assertEqual(model.status_view([])["state"], "idle")

    def test_first_sentence(self):
        for text, want in (("# 제목\n본문", "제목"), ("버전 1.2로. 끝", "버전 1.2로."), ("", None), (None, None)):
            self.assertEqual(model.first_sentence(text), want)
        self.assertEqual(len(model.first_sentence("가" * 500)), 200)


if __name__ == "__main__":
    unittest.main()
