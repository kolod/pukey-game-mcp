"""Plays 99 Showdowns in Hell without a model: pukey_planner chooses each turn, the MCP bridge carries it out.

Start the game with start_pukey.ps1 first. The game window must stay visible, because the title screen and the
coin need real key presses. The bot stops and prints the scene when it meets anything it does not know.
"""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import shutil
import sys
from time import monotonic, sleep

import pukey_input
from pukey_mcp import CATALOG_FILE, DEFAULT_MAILBOX, Game
from pukey_planner import (BELL, BLESSING, CHECK, COIN, COIN_ABV, FIST, GIVES, KISS, PLAYABLE,
                           Position, average_value, plan)

SAVE_FILE = Path(os.path.expandvars(
    r"%USERPROFILE%\AppData\LocalLow\AllianceArts\PUKEY_GODDESS_SHOT_TRICK\ChallengeData.sav"))
BACKUP_DIR = Path(__file__).resolve().parent.parent / "work" / "challenge-backups"

# Souls worth buying, best first: max intoxication, hand size, then the cards the planner uses.
SOULS = [
    "Cursed Soul Ⅲ", "Cursed Soul Ⅱ", "Cursed Soul Ⅰ", "Benevolent Soul", "Courageous Soul", "Faithful Soul",
    "Hopeful Soul", "Just Soul", "Disciplined Soul", "Prudent Soul", "Golden Soul", "Silver Soul",
    "Greedy Soul Ⅰ", "Greedy Soul Ⅱ", "Greedy Soul Ⅲ", "Greedy Soul Ⅳ", "Lost Soul Ⅰ", "Lost Soul Ⅱ", "Lost Soul Ⅲ",
    "Prideful Soul Ⅰ", "Prideful Soul Ⅱ", "Prideful Soul Ⅲ", "Prideful Soul Ⅳ",
    "Lustful Soul Ⅰ", "Lustful Soul Ⅱ", "Lustful Soul Ⅲ", "Lustful Soul Ⅳ",
]
# Souls for one round only, bought when there are coins to spare.
ROUND_SOULS = ["Drunkard's Soul", "Blessed Soul", "Greedy Soul Ⅴ", "Prideful Soul Ⅴ"]
# Cards in the order they are given up when the hand is over its limit, and how many of each are worth keeping.
# Double-Fist stays to the end: it is the card that makes Femme take the glass left for her.
DISCARD_ORDER = ["Cool Off", "Resetting Shot", "Doping", "Breakthrough", KISS, BELL, CHECK, COIN, BLESSING, FIST]
KEEP_AT_MOST = {FIST: 1, CHECK: 1, BELL: 1, KISS: 1, COIN: 1}
# How unwelcome each rule is; a proposal is changed from 2 up. Rules not listed do no harm.
RULE_COST = {"Astaquila": 2, "Femme's Blessing": 3, "Demon's Decree": 1, "Hangover": 1, "Limit": 1,
             "Brain Fog": 1, "Trick Tax": 1}
# Rules that strengthen the drinks are also unwelcome this close to the own limit.
RULE_MARGIN = {"Double": 10, "Triple": 15, "Sudden Death": 5, "Hellspirytus": 9, "Armageddon": 9}
TRICK_TAX_COINS = 100
# Below this value the round is started again from the title screen, which costs nothing, while a loss costs a
# candle. Without candles left the bot gives up earlier.
HOPELESS = 0.15
HOPELESS_LAST = 0.25
# A jump ahead is taken when the own limit is at least this share of Femme's limit in the target round.
JUMP_SHARE = 0.5
# In 99 Showdowns Femme's limits are the ones in the game data times this.
LIMIT_SCALE = 1.5
SCENE_KEYS = ("scene", "choice_purpose", "glass_purpose", "turn", "proposed_drinks")


class Stop(Exception):
    """The bot met something it must not guess about."""


def action_ids(state):
    return [action["id"] for action in state["actions"]]


def by_label(state):
    return {action["label"]: action["id"] for action in state["actions"]}


def positions(state):
    """Glass numbers from left to right; they do not always start at 1."""
    return sorted(glass["position"] for glass in state.get("glasses", []))


def passive_level(name):
    return 4 if "MAX" in name else int(name[-1])


def read_position(state):
    """Translate the bridge state into the planner's Position."""
    me, her = state["player"], state["opponent"]
    rules = {rule["name"] for rule in state.get("rules", [])}
    # Cards say whether they are usable only once the set is locked in.
    locked = state["scene"] in ("before_turn", "glass_selection")
    usable, held, bell_level, intake = Counter(), Counter(), 1, 0
    for card in state.get("cards", []):
        name = card["name"]
        if name.startswith("Demon's Liver"):
            intake -= passive_level(name)
        elif name.startswith("Bad Buzz"):
            intake += passive_level(name)
        if name not in PLAYABLE:
            continue
        held[name] += 1
        enough = me["alcohol"] >= (card.get("required_alcohol") or 0) and not card.get("sealed")
        if card.get("usable") if locked else enough:
            usable[name] += 1
        if name == BELL:
            bell_level = min(4, card.get("level") or 1)
    if "Trick Tax" in rules:
        affordable = state.get("coins", 0) // TRICK_TAX_COINS
        for name in (BLESSING, COIN, FIST, KISS, BELL, CHECK):
            usable[name] = min(usable[name], affordable)
            affordable -= usable[name]
    return Position(me["alcohol"], me["max_alcohol"], her["alcohol"], her["max_alcohol"],
                    dict(usable), dict(held), rules, bell_level, intake)


def drink_set(drinks):
    return [(drink["base_alcohol"], drink["name"]) for drink in drinks]


class Bot:
    def __init__(self, game, jumps=True):
        self.game = game
        self.jumps = jumps
        self.started = monotonic()
        self.round = None
        self.my_limit = 0

    def log(self, *parts):
        print(int(monotonic() - self.started), *parts, flush=True)

    # Reading the state and sending actions.

    def state(self):
        """Read the state; the bridge can miss a request while the game loads."""
        for attempt in range(6):
            try:
                return self.game.state()
            except RuntimeError:
                if attempt == 5:
                    raise
                sleep(0.4)

    def wait(self, ready, seconds, what):
        """Read the state until ready(state) is true."""
        deadline = monotonic() + seconds
        while monotonic() < deadline:
            state = self.state()
            if ready(state):
                return state
            sleep(0.15)
        raise Stop(f"waited too long for {what}")

    def settled(self, seconds=45):
        """Skip talk and wait until the same decision has been on screen for a moment."""
        deadline, previous, since = monotonic() + seconds, None, monotonic()
        while monotonic() < deadline:
            state = self.state()
            ids = action_ids(state)
            skip = next((name for name in ("skip_comic", "advance_dialogue") if name in ids), None)
            if skip:
                self.game.act(skip, state["revision"])
                previous = None
                sleep(0.35)
                continue
            current = [state.get(key) for key in SCENE_KEYS] + [ids, state.get("player")]
            if current != previous:
                previous, since = current, monotonic()
            # before_turn stays for a moment after a turn has ended, so give it longer.
            elif ids and monotonic() - since > (2.6 if state["scene"] == "before_turn" else 1.2):
                return state
            sleep(0.2)
        raise Stop("the scene did not settle")

    def act(self, action_id, state, reason="My move"):
        """Send an action once. Only a refusal for a stale state is tried again, as nothing was sent then."""
        for _ in range(4):
            result = self.game.act(action_id, state["revision"], reason)
            if result.get("ok"):
                return True
            if "state has changed" not in str(result.get("error")):
                break
            sleep(0.8)
            fresh = self.state()
            if any(fresh.get(key) != state.get(key) for key in SCENE_KEYS) or action_id not in action_ids(fresh):
                break
            state = fresh
        self.log("  not sent", action_id, result.get("error"))
        return False

    def must(self, action_id, state, reason="My move"):
        if not self.act(action_id, state, reason):
            raise Stop(f"{action_id} was refused")

    # Cards and glasses.

    def play_card(self, name, reason):
        for _ in range(3):
            state = self.state()
            action_id = by_label(state).get("Play card: " + name)
            if action_id and self.act(action_id, state, reason):
                sleep(0.7)
                return
            sleep(1.2)
        raise Stop(f"could not play {name}")

    def pick_glass(self, index, purpose, seconds=12, reason="This one"):
        """Choose a glass by its place from the left, as a card target or as my drink."""
        began = monotonic()

        def ready(state):
            shown = state.get("glass_purpose")
            # When the last card is spent the game goes straight to drinking, but the bridge still reports a target.
            leftover = (purpose == "drink" and shown == "card_target" and monotonic() - began > 3
                        and "return_from_card" not in action_ids(state))
            places = positions(state)
            return ((shown == purpose or leftover) and len(places) > index
                    and f"select_glass_{places[index]}" in action_ids(state))

        self.wait(ready, seconds, f"glass {index + 1} ({purpose})")
        sleep(0.3)
        state = self.wait(ready, 3, f"glass {index + 1} ({purpose})")
        self.must(f"select_glass_{positions(state)[index]}", state, reason)

    def pick_second_glass(self, index):
        """Choose the other glass of Double-Fist; the glasses keep their numbers."""
        def number(state):
            places = positions(state)
            return places[index] if len(places) == 3 else index + 1

        def ready(state):
            free = [glass["position"] for glass in state.get("glasses", []) if glass["selectable"]]
            return number(state) in free and f"select_glass_{number(state)}" in action_ids(state)

        state = self.wait(ready, 18, "the second glass")
        self.must(f"select_glass_{number(state)}", state, "And this one")

    def check(self, index):
        """Play a Check and return every glass it shows, by place."""
        self.play_card(CHECK, "Let me look first")
        self.pick_glass(index, "card_target")
        seen = {}

        def look(state):
            places = positions(state)
            for glass in state.get("glasses", []):
                if glass.get("base_alcohol") is not None:
                    seen[places.index(glass["position"])] = (glass["base_alcohol"], glass["drink"])
            return index in seen

        self.wait(look, 15, "the checked glass")
        # From level 2 a second glass may be shown a little later.
        sleep(0.9)
        state = self.state()
        look(state)
        if "return_from_card" in action_ids(state):
            self.act("return_from_card", state)
        return seen

    def flip_coin(self, index, side):
        """Play Heaven or Hell and return the side that landed."""
        self.play_card(COIN, "Leave it to the gods")
        self.pick_glass(index, "card_target")
        stop = "stop_coin_flip_" + side
        for _ in range(3):
            state = self.wait(lambda state: stop in action_ids(state), 12, "the coin")
            stopped = self.game.act(stop, state["revision"], "Stop")
            face = stopped.get("face")
            # Try again only while the coin is still spinning.
            if stopped.get("ok") or stop not in action_ids(self.state()):
                break
        state = self.settled()
        last = state.get("last_coin_flip") or {}
        if not face and last.get("turn") == state.get("turn"):
            face = last.get("face")
        self.log("  coin wanted", side, "got", face)
        if face not in COIN_ABV:
            raise Stop("the side of the coin is unknown")
        return face

    def bless(self, index):
        """Play one Demon's Blessing and wait until the card is gone."""
        def count(state):
            return sum(card["name"] == BLESSING for card in state.get("cards", []))

        before = count(self.state())
        self.play_card(BLESSING, "Bless this glass")
        self.pick_glass(index, "card_target")
        began = monotonic()

        def spent(state):
            if not state["actions"]:
                return False
            if state["scene"] == "before_turn":
                return count(state) == before - 1
            return (state["scene"] == "glass_selection" and monotonic() - began > 7
                    and "return_from_card" not in action_ids(state))

        self.wait(spent, 15, "the blessing")
        sleep(1)

    # Decisions.

    def play_turn(self, state):
        """Play one whole turn, planning again after each Check and coin. False means the turn is hopeless."""
        drinks, known, coined = drink_set(state["before_shuffle"]), {}, {}
        while True:
            value, step = plan(read_position(state), drinks, known, coined)
            self.log("  plan", round(value, 2), step, "known", known, coined or "")
            last = not (state.get("candles") or {}).get("current")
            if value < (HOPELESS_LAST if last else HOPELESS) and not known and not coined:
                return False
            if step[0] == "check":
                known.update(self.check(step[1]))
                left = list(drinks)
                for drink in known.values():
                    if drink not in left:
                        raise Stop(f"saw {drink}, which is not in the set {drinks}")
                    left.remove(drink)
            elif step[0] == "coin":
                coined[step[1]] = COIN_ABV[self.flip_coin(step[1], step[2])]
            else:
                break
            state = self.settled()
            if state["scene"] != "before_turn":
                # No card can be played any more, only a glass chosen.
                state = {**state, "cards": []}
        while step[0] == "bless":
            for _ in range(step[2]):
                self.bless(step[1])
            step = step[3]
        if step[0] == "drink":
            state = self.settled()
            # A refusal is fine when the game has moved on to the glasses by itself.
            if (state["scene"] == "before_turn" and not self.act("draw", state, "Ready")
                    and self.state()["scene"] == "before_turn"):
                raise Stop("could not start picking a glass")
            self.pick_glass(step[1], "drink", 20)
        elif step[0] == "fist":
            self.play_card(FIST, "Both of these are mine")
            self.pick_glass(step[1][0], "drink", 20)
            sleep(1.2)
            self.pick_second_glass(step[1][1])
        elif step[0] == "bell":
            self.play_card(BELL, "Feeling dizzy?")
            self.pick_glass(step[1], "drink", 20)
        elif step[0] == "kiss":
            self.play_card(KISS, "Come here")
            self.pick_glass(step[1], "drink", 20)
        sleep(1.5)
        return True

    def answer_drinks(self, state):
        """Lock the set in, or change it when a random one is clearly better for its price."""
        pos, drinks = read_position(state), drink_set(state["proposed_drinks"])
        value, _ = plan(pos, drinks)
        other = average_value(pos)
        cost, coins = state.get("hand_left_cost") or 0, state["coins"]
        # Coins are capped at 999, so near the cap they are worth little.
        rich = coins > 850
        needed = cost * (0.0003 if rich else 0.0012) + (0.01 if cost == 0 else 0.02 if rich else 0.05)
        change = other - value > needed and cost + 60 <= coins
        self.log(f"turn {state.get('turn')}: me {pos.me}/{pos.my_limit}, Femme {pos.her}/{pos.her_limit}, "
                 f"coins {coins}, {dict(Counter(card['name'] for card in state.get('cards', [])))}")
        self.log("  set", [abv for abv, _ in drinks], [name for _, name in drinks if name in GIVES], sorted(pos.rules),
                 "value", round(value, 2), "other", round(other, 2), "cost", cost, "change" if change else "lock in")
        self.act("hand_left" if change else "hand_right", state, "Another set" if change else "This will do")
        sleep(1)

    def answer_rule(self, state):
        """Accept the proposed rules, or pay to change them when they are bad for me."""
        names = [rule["name"] for rule in state["proposed_rules"]]
        me, her = state["player"], state["opponent"]
        margin, gap = me["max_alcohol"] - me["alcohol"], her["max_alcohol"] - her["alcohol"]
        harm = 0
        for name in names:
            harm += RULE_COST.get(name, 0)
            if margin <= RULE_MARGIN.get(name, -1):
                harm += 2
            if name == "Last Call" and gap <= max(9, her["max_alcohol"] / 4):
                harm += 1
            if name == "Chaos Trick":
                harm += sum(card["name"] == BLESSING for card in state.get("cards", []))
        cost, coins = state.get("hand_left_cost") or 0, state["coins"]
        # The worst rules are worth any price that can be paid.
        change = coins >= cost + 60 if harm >= 3 else harm == 2 and cost <= (100 if coins < 600 else 200)
        change = change and coins >= cost
        self.log("  rule", names, "cost", cost, "harm", harm, "change" if change else "accept")
        self.act("hand_left" if change else "hand_right", state, "Another idea?" if change else "Fine by me")
        sleep(2)

    def discard(self, state):
        """Give up the least useful cards. Marks already on screen are respected when they are enough."""
        if not (state.get("discard_can_confirm") and state.get("discard_remaining") == 0):
            seen, ranked = Counter(), []
            for card in state["cards"]:
                name = card["name"]
                seen[name] += 1
                rank = DISCARD_ORDER.index(name) if name in DISCARD_ORDER else 0
                if seen[name] > KEEP_AT_MOST.get(name, 99):
                    rank -= 20
                ranked.append((rank, name))
            # Cards already marked count towards the number required.
            chosen = [name for _, name in sorted(ranked, key=lambda item: item[0])]
            for card in state["cards"]:
                if card.get("selected"):
                    chosen.remove(card["name"])
            chosen = chosen[:state["discard_remaining"]]
            self.log("  discard", chosen)
            for name in chosen:
                state = self.state()
                toggle = next((card.get("toggle_action_id") for card in state["cards"]
                               if card["name"] == name and not card.get("selected")), None)
                if not toggle:
                    raise Stop(f"{name} cannot be marked for discard")
                self.must(toggle, state, "Letting this one go")
                sleep(0.5)
            state = self.state()
            if not state.get("discard_can_confirm"):
                raise Stop("the discard cannot be confirmed")
        self.must("confirm_discard", state, "These can go")
        sleep(2.2)

    # Between rounds.

    def back_up(self):
        """Keep a copy of the mode's save for each round."""
        BACKUP_DIR.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SAVE_FILE, BACKUP_DIR / f"ChallengeData-round{self.round}.sav")

    def shop(self, state):
        """Buy the souls worth having and return the state afterwards."""
        while True:
            offers = {label.split(" (")[0].removeprefix("Examine · "): action_id
                      for label, action_id in by_label(state).items() if "Soul" in label}
            wanted = SOULS + (ROUND_SOULS if state["coins"] >= 700 else [])
            name = next((soul for soul in wanted if soul in offers), None)
            if not name or state["coins"] < 100:
                self.log("  left on sale", list(offers))
                return state
            self.must(offers[name], state, name)
            sleep(0.8)
            state = self.settled()
            if (state.get("exploration_offer") or {}).get("name") != name:
                raise Stop(f"expected the offer of {name}")
            self.must("hand_right", state, "I will take it")
            sleep(0.8)
            state = self.settled()
            if state["scene"] != "exploration":
                close = next((x for x in ("soul_result_ok", "key_enter") if x in action_ids(state)), None)
                if not close:
                    raise Stop("the result of the soul cannot be closed")
                self.act(close, state)
                sleep(1)
                state = self.settled()
            self.log("  bought", name, "coins", state["coins"])

    def leave_restroom(self, state):
        """After a loss: one candle is gone, a Cursed Soul may be on sale, and the same round follows."""
        self.log("RESTROOM after a loss, candles", state.get("candles"))
        state = self.shop(state)
        back = by_label(state).get("Back to the Bar · Bar")
        if not back:
            raise Stop("no way back to the bar")
        self.must(back, state, "One more time")
        sleep(2)

    def jump(self, labels, coins):
        """The label of the largest jump ahead that is affordable and not too hard, if any."""
        if not self.jumps or not CATALOG_FILE.is_file():
            return None
        levels = json.loads(CATALOG_FILE.read_text(encoding="utf-8"))["levels"]
        limits = next((level["opponent_limits"] for level in levels if len(level["opponent_limits"]) == 99), None)
        for rounds, cost in ((10, 800), (5, 400)):
            label = next((text for text in labels if text.startswith(f"Challenge {rounds} ")), None)
            target = self.round + rounds
            if limits and label and coins >= cost + 50 and target <= 99:
                limit = limits[target - 1] * LIMIT_SCALE
                if self.my_limit >= JUMP_SHARE * limit:
                    self.log(f"  jump to round {target}, Femme's limit is about {limit:.0f}")
                    return label
        return None

    def talk(self, state):
        """Answer Femme's menu: start the next round or jump ahead."""
        choices = by_label(state)
        if "Challenge the Next Round" not in choices:
            raise Stop("unknown choice")
        label = self.jump(choices, state["coins"]) or "Challenge the Next Round"
        self.must(choices[label], state, "Next round")
        sleep(1)

    # The title screen and the pause menu ignore injected clicks, so they need real keys.

    def press(self, key):
        keys, hwnd = self.game.focus_game()
        if not keys:
            raise Stop("cannot bring the game window to the front; keep it visible")
        keys.tap(key)
        sleep(0.45)
        return hwnd

    def focus_button(self, button, key):
        """Press an arrow key until the wanted button is lit."""
        for _ in range(8):
            _, hwnd = self.game.focus_game()
            if hwnd and pukey_input.button_lit(hwnd, *button):
                sleep(0.25)
                if pukey_input.button_lit(hwnd, *button):
                    return
            self.press(key)
        raise Stop("the menu button did not get the focus")

    def enter_mode(self):
        """From the title screen continue 99 Showdowns. A new game is never started here."""
        sleep(1.5)
        self.focus_button(pukey_input.SHOWDOWNS_BUTTON, "down")
        self.press("enter")
        state = self.wait(lambda state: state["scene"] == "choice" and state["actions"], 10, "the continue menu")
        action_id = next((x for label, x in by_label(state).items() if label.startswith("Continue Round")), None)
        if not action_id:
            raise Stop("there is no round to continue")
        self.must(action_id, state, "Once more")
        self.round = None
        sleep(3)

    def leave_round(self):
        """Give up the current match through the pause menu; the round can then be started again."""
        self.press("esc")
        self.wait(lambda state: state["scene"] == "menu", 5, "the menu")
        sleep(0.5)
        self.focus_button(pukey_input.TITLE_SCREEN_BUTTON, "down")
        self.press("enter")
        self.wait(lambda state: state["scene"] == "confirmation", 5, "the confirmation")
        sleep(0.5)
        self.focus_button(pukey_input.YES_BUTTON, "up")
        self.press("enter")
        self.wait(lambda state: state["scene"] == "title" and state["actions"], 25, "the title screen")

    def run(self, seconds, rounds):
        """Play until the time or the number of rounds is used up."""
        finished = 0
        while monotonic() - self.started < seconds:
            state = self.settled()
            scene, ids = state["scene"], action_ids(state)
            if scene == "title":
                self.enter_mode()
            elif scene == "exploration":
                talk = by_label(state).get("Talk · Femme")
                if not talk:
                    self.leave_restroom(state)
                    continue
                if self.round != state["round"]:
                    self.round = state["round"]
                    self.back_up()
                    self.log(f"BAR before round {self.round}, coins {state['coins']}, "
                             f"limit {state['player']['max_alcohol']}")
                    if rounds and finished >= rounds:
                        break
                    state = self.shop(state)
                self.my_limit = state["player"]["max_alcohol"]
                self.must(by_label(state)["Talk · Femme"], state, "Another round")
                sleep(0.8)
            elif scene == "choice":
                self.talk(state)
            elif scene == "hand_choice" and state.get("choice_purpose") == "drink_offer":
                self.answer_drinks(state)
            elif scene == "hand_choice" and state.get("choice_purpose") == "rule_offer":
                self.answer_rule(state)
            elif scene == "before_turn" or scene == "glass_selection" and state.get("glass_purpose") == "drink":
                if not self.play_turn(state):
                    self.log("HOPELESS: starting the round again")
                    self.leave_round()
            elif scene == "discard":
                self.discard(state)
            elif scene == "game_over":
                # OK appears a little later than the screen itself.
                if "game_over_ok" in ids:
                    finished += 1
                    self.log("ROUND END, coins", state.get("coins"))
                    self.act("game_over_ok", state, "Good game")
                sleep(1)
            else:
                raise Stop("unknown scene")
        self.log("END, rounds finished:", finished)


def show_plan(bot):
    """Print what the bot would do now, without touching the game."""
    state = bot.state()
    drinks = state.get("proposed_drinks") or state.get("before_shuffle")
    if not state.get("player") or not drinks:
        print("There is no set of drinks to plan for in the scene", state["scene"])
        return
    pos = read_position(state)
    print(pos)
    print("set", drink_set(drinks), "plan", plan(pos, drink_set(drinks)), "average set", round(average_value(pos), 3))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--minutes", type=float, default=10, help="how long to play; the current step is finished")
    parser.add_argument("--rounds", type=int, default=0, help="stop in the bar after this many rounds")
    parser.add_argument("--no-jumps", action="store_true", help="never pay to jump ahead by 5 or 10 rounds")
    parser.add_argument("--plan", action="store_true", help="only print the plan for the current table")
    args = parser.parse_args()
    bot = Bot(Game(DEFAULT_MAILBOX), jumps=not args.no_jumps)
    if args.plan:
        show_plan(bot)
        return
    try:
        bot.run(args.minutes * 60, args.rounds)
    except Stop as stop:
        state = bot.state()
        bot.log("STOP:", stop, "| scene", state["scene"], state.get("choice_purpose"), state.get("glass_purpose"),
                [action["label"] for action in state["actions"]][:9])
        sys.exit(1)


if __name__ == "__main__":
    main()
