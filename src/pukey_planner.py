"""Turn planner for the bot: picks the best order of cards and glasses for one turn.

It knows nothing about the running game. The bot describes the table with a Position and the drink set, and
gets back an estimated chance to win and the next step. Every arrangement of the glasses that fits what is
already known is tried with every useful order of cards.
"""

from dataclasses import dataclass, field
from itertools import permutations
from math import exp

CHECK = "Check"
FIST = "Double-Fist"
BLESSING = "Demon's Blessing"
COIN = "Heaven or Hell"
BELL = "Bell of Confusion"
KISS = "Pukey Kiss"
# Cards the planner can play. The others stay in the hand or are discarded.
PLAYABLE = (CHECK, FIST, BLESSING, COIN, BELL, KISS)
# House Special drinks and the card each one gives after it is drunk.
GIVES = {"Mammotreau": BLESSING, "Lucifabsinthe": COIN, "Belphemead": BELL, "Asmoretto": KISS}
BELL_SUCCESS = {1: 0.5, 2: 0.7, 3: 0.9, 4: 1.0}
# The coin turns a glass into Hellspirytus (tails) or Water (heads).
COIN_ABV = {"back": 9, "front": -3}
MAX_ABV = 99
# Femme does not pick evenly between the two glasses left: she took the stronger one in 15 of 37 cases seen, and
# never one strengthened by Demon's Blessing (0 of 4). These are chances for the stronger glass.
PICKS_STRONGER = 0.4
PICKS_BLESSED = 0.15
BLESSED_ABV = 15
# What a strengthened glass is worth while the card that delivers it is still missing.
UNDELIVERED = 0.45
# Discount for each further turn a match is expected to need, so that a quick win is preferred to a slow one.
TURN_COST = 0.04
# How much of the strength of Demon's Blessing counts for later turns: once my intoxication is high enough for its
# best level within reach, and before that. ROOM is the distance to my limit that is kept free.
READY = 0.75
EARLY_BLESSING = 0.6
ROOM = 12
# Cards in the order they are given up when the hand is over its limit, and how many of each are worth keeping.
# Double-Fist stays to the end: it is the card that makes Femme take the glass left for her.
DISCARD_ORDER = ("Cool Off", "Resetting Shot", "Doping", "Breakthrough", KISS, BELL, CHECK, COIN, BLESSING, FIST)
KEEP_AT_MOST = {FIST: 1, CHECK: 1, BELL: 1, KISS: 1, COIN: 1}
# A glass strengthened by at least two Blessings and sure to reach Femme is not saved for later from this ABV up.
COMBO_ABV = 30
WEAK, STRONG = (1, "Hellmouth"), (5, "Hellquila")


@dataclass
class Position:
    """The table before a turn. Card counts are kept by card name."""

    me: int
    my_limit: int
    her: int
    her_limit: int
    usable: dict                       # cards that can be played this turn
    held: dict                         # all cards in the hand
    rules: set = field(default_factory=set)
    bell_level: int = 1
    intake: int = 0                    # change per glass from Demon's Liver and Bad Buzz
    hand_limit: int = 99


def blessing_factor(alcohol):
    """How many times one Demon's Blessing multiplies a glass at this intoxication."""
    return next((factor for needed, factor in ((46, 5), (34, 4), (22, 3), (10, 2)) if alcohol >= needed), 1)


def discard_choice(names, count):
    """The names of the cards to give up, least useful first. Spare copies go before anything else."""
    seen, ranked = {}, []
    for name in names:
        seen[name] = seen.get(name, 0) + 1
        rank = DISCARD_ORDER.index(name) if name in DISCARD_ORDER else 0
        if seen[name] > KEEP_AT_MOST.get(name, 99):
            rank -= 20
        ranked.append((rank, name))
    return [name for _, name in sorted(ranked, key=lambda item: item[0])[:count]]


def picks_first(one, two):
    """Chance that Femme takes the first of two glasses, judged by their ABV."""
    if one == two:
        return 0.5
    stronger = PICKS_BLESSED if max(one, two) >= BLESSED_ABV else PICKS_STRONGER
    return stronger if one > two else 1 - stronger


def potential(me, my_limit, held):
    """Rough intoxication that the cards in hand can still give Femme on later turns."""
    blessings = held.get(BLESSING, 0)
    if not blessings:
        return held.get(COIN, 0) * 3
    # The cards are kept for the strongest level that can be reached with room left for the last glasses.
    reachable = max(me, my_limit - ROOM)
    factor, weight = blessing_factor(reachable), READY
    if factor > blessing_factor(me):
        weight = EARLY_BLESSING
    # Only these cards make sure that a strengthened glass reaches her.
    deliveries = held.get(FIST, 0) + held.get(KISS, 0) + held.get(BELL, 0) * 0.5
    base, total = (9 if held.get(COIN) else 5), 0.0
    while blessings > 0:
        used = 1
        while used < blessings and base * factor ** used < 90:
            used += 1
        total += (min(MAX_ABV, base * factor ** used) - 4) * (1 if deliveries >= 1 else UNDELIVERED)
        blessings -= used
        deliveries -= 1
        base = 5
    return weight * total


def outlook(me, my_limit, her, her_limit, held):
    """Estimated chance to win from here: turns I can last against turns Femme needs."""
    gap = her_limit - her
    left = max(gap - potential(me, my_limit, held), gap * 0.12, 1)
    lasts = (my_limit - me) / 2.6 + 0.25 * held.get(CHECK, 0) + 0.15 * held.get(FIST, 0)
    # High limits are reached with strengthened glasses, so she gains faster there.
    needs = max(1, left / min(20, 4.2 + 0.065 * max(0, her_limit - 20)))
    edge = (lasts - needs) * (0.75 if her_limit < 60 else 0.35)
    # A discount keeps hard positions apart; subtracting a price would push them all to zero.
    return 0.97 / (1 + exp(-max(-30, min(30, edge)))) * exp(-TURN_COST * needs)


def result(pos, mine, hers, held, drunk, kiss=False):
    """Value of a finished turn: over 1 for a win, 0 for a loss, otherwise the outlook."""
    gain = sum(max(0, abv + pos.intake) if abv > 0 else abv for abv in mine)
    given = sum(hers)
    if "Demon's Decree" in pos.rules:
        given = -abs(given)
    if kiss:
        given, gain = given + gain, 0
    me, her, my_limit = max(0, pos.me + gain), max(0, pos.her + given), pos.my_limit
    if "Femme's Blessing" in pos.rules and sum(mine) <= sum(hers):
        my_limit -= 10
    bust = me >= my_limit
    if her >= pos.her_limit + (10 if "Last Call" in pos.rules else 0):
        if bust:
            return 0.3  # A draw only restarts the round.
        # Overkill brings coins and my own intoxication brings experience.
        return 1 + min(her - pos.her_limit, 99) * 0.0006 + min(me, 60) * 0.0012
    if bust:
        return 0.0
    if her >= pos.her_limit:
        her = pos.her_limit - 6  # Last Call without an Overkill.
    held = dict(held)
    for name in drunk:
        if name in GIVES:
            held[GIVES[name]] = held.get(GIVES[name], 0) + 1
    over = sum(held.values()) - pos.hand_limit
    if over > 0:
        for name in discard_choice([name for name, count in held.items() for _ in range(count)], over):
            held[name] -= 1
    return outlook(me, my_limit, her, pos.her_limit, held)


def without(cards, name, count=1):
    """The same cards after playing some of them."""
    return {**cards, name: max(0, cards.get(name, 0) - count)}


def plan(pos, drinks, known=None, coined=None):
    """Return (value, step) for the set of three (ABV, name) drinks.

    known maps a glass index to its drink, coined maps a glass index to the ABV the coin gave it.
    A step is ("drink", i), ("fist", (i, j)), ("bell", i), ("kiss", i), ("check", i), ("coin", i, side) or
    ("bless", i, times, next step). The bot plans again after a Check or a coin.
    """
    known, coined = known or {}, coined or {}
    factor = blessing_factor(pos.me)
    # Under Trick Tax every card costs coins.
    tax = 0.03 if "Trick Tax" in pos.rules else 0.0
    layouts = [layout for layout in set(permutations(drinks))
               if all(layout[i] == drink for i, drink in known.items())]

    def finish(layouts, usable, held, mods):
        """The last step of the turn: choose the glasses."""
        def abv(layout, i):
            times, fixed = mods.get(i, (1, None))
            value = layout[i][0] if fixed is None else fixed
            return min(MAX_ABV, value * times) if value > 0 else value

        options = []
        # Among equal options the last glass is mine: the first one held a strong drink more often than expected.
        for i in (2, 1, 0):
            j, k = (other for other in range(3) if other != i)
            single = bell = kiss = fist = 0.0
            no_bell, no_fist = without(held, BELL), without(held, FIST)
            chance = BELL_SUCCESS[pos.bell_level]
            for layout in layouts:
                mine, one, two, name = abv(layout, i), abv(layout, j), abv(layout, k), [layout[i][1]]
                first = picks_first(one, two)
                single += (first * result(pos, [mine], [one], held, name)
                           + (1 - first) * result(pos, [mine], [two], held, name))
                if usable.get(BELL):
                    failed = (first * result(pos, [mine], [one], no_bell, name)
                              + (1 - first) * result(pos, [mine], [two], no_bell, name))
                    bell += chance * result(pos, [mine], [one, two], no_bell, name) + (1 - chance) * failed
                if usable.get(KISS):
                    # The hand is lost after Pukey Kiss.
                    kiss += (first * result(pos, [mine], [one], {}, name, True)
                             + (1 - first) * result(pos, [mine], [two], {}, name, True))
                if usable.get(FIST):
                    fist += result(pos, [one, two], [mine], no_fist, [layout[j][1], layout[k][1]])
            total = len(layouts)
            options.append((single / total, ("drink", i)))
            if usable.get(BELL):
                options.append((bell / total - tax - 0.004, ("bell", i)))
            if usable.get(KISS):
                options.append((kiss / total - tax, ("kiss", i)))
            if usable.get(FIST):
                options.append((fist / total - tax - 0.004, ("fist", (j, k))))
        return max(options, key=lambda option: option[0])

    def bless(layouts, usable, held, mods):
        best = finish(layouts, usable, held, mods)
        if factor == 1:
            return best
        for i in range(3):
            times, fixed = mods.get(i, (1, None))
            for count in range(1, min(usable.get(BLESSING, 0), 5) + 1):
                value, step = finish(layouts, without(usable, BLESSING, count), without(held, BLESSING, count),
                                     {**mods, i: (times * factor ** count, fixed)})
                value -= (tax + 0.002) * count
                if value > best[0] + 1e-9:
                    best = value, ("bless", i, count, step)
        return best

    def coin(layouts, usable, held, mods):
        best = bless(layouts, usable, held, mods)
        if usable.get(COIN):
            for i in range(3):
                if i in mods:
                    continue
                for side, abv in COIN_ABV.items():
                    value, _ = bless(layouts, without(usable, COIN), without(held, COIN), {**mods, i: (1, abv)})
                    value -= tax + 0.003
                    if value > best[0] + 1e-9:
                        best = value, ("coin", i, side)
        return best

    def check(layouts, usable, held, mods):
        best = coin(layouts, usable, held, mods)
        if not usable.get(CHECK) or len(layouts) < 2:
            return best
        for i in range(3):
            if i in mods:
                continue
            found = {}
            for layout in layouts:
                found.setdefault(layout[i], []).append(layout)
            if len(found) < 2:
                continue
            value = sum(len(group) * check(group, without(usable, CHECK), without(held, CHECK), mods)[0]
                        for group in found.values()) / len(layouts) - tax - 0.004
            if value > best[0] + 1e-9:
                best = value, ("check", i)
        return best

    return check(layouts, pos.usable, pos.held, {i: (1, abv) for i, abv in coined.items()})


def combo(pos, drinks, known, coined):
    """The step that gives Femme a glass with several Blessings through Double-Fist, or None if it is not ready.

    plan() tends to save these cards for a stronger level, and the match gets longer while they wait.
    """
    factor, cards = blessing_factor(pos.me), pos.usable.get(BLESSING, 0)
    if factor == 1 or cards < 2 or not pos.usable.get(FIST) or "Demon's Decree" in pos.rules:
        return None

    def blessed(abv):
        """The number of Blessings to play on this ABV and the result."""
        count = next((n for n in range(2, cards) if abv * factor ** n >= 90), cards)
        return count, min(MAX_ABV, abv * factor ** count)

    values = {i: drink[0] for i, drink in known.items()} | coined
    if len({abv for abv, _ in drinks}) == 1:
        values = {i: drinks[0][0] for i in range(3)} | values
    unknown = [abv for abv, _ in drinks]
    for abv, _ in known.values():
        unknown.remove(abv)
    worst = max(unknown, default=0)

    def survives(i):
        """Whether I can take the other two glasses, whatever is in them."""
        mine = [values.get(j, worst) for j in range(3) if j != i]
        return pos.me + sum(max(0, abv + pos.intake) if abv > 0 else abv for abv in mine) < pos.my_limit

    ready = [i for i in values if values[i] > 0 and blessed(values[i])[1] >= COMBO_ABV and survives(i)]
    if ready:
        best = max(ready, key=lambda i: values[i])
        return "bless", best, blessed(values[best])[0], ("fist", tuple(j for j in range(3) if j != best))
    if pos.usable.get(COIN) and not coined and blessed(COIN_ABV["back"])[1] >= COMBO_ABV:
        free = next((i for i in (2, 1, 0) if i not in known and survives(i)), None)
        if free is not None:
            return "coin", free, "back"
    return None


def next_step(pos, drinks, known, coined):
    """Return (value, step) like plan(), but play a ready combo unless the plan expects to win this turn."""
    value, step = plan(pos, drinks, known, coined)
    return value, step if value > 1 else combo(pos, drinks, known, coined) or step


def average_value(pos):
    """Expected value of a new random set, to compare with the one on offer."""
    weak, strong = WEAK, STRONG
    if "Sudden Death" in pos.rules:
        weak = STRONG
    if "Hellspirytus" in pos.rules:
        strong = (8, "Hellspirytus")  # Between Hellquila and the 9 of Hellspirytus.
    if "Water Chaser" in pos.rules:
        weak = (-1, "Water")
    if "Armageddon" in pos.rules:
        weak, strong = (-3, "Water"), (9, "Hellspirytus")
    times = 3 if "Triple" in pos.rules else 2 if "Double" in pos.rules else 1
    weak, strong = (weak[0] * times, weak[1]), (strong[0] * times, strong[1])
    # The game's own odds, drink_sets in its general data. A third of the plain strong drinks are Mammotreau.
    special = (strong[0], "Mammotreau") if strong[0] == 5 * times else strong
    odds = ((0.30, (strong, weak, weak)), (0.15, (special, weak, weak)),
            (0.20, (strong, strong, weak)), (0.20, (special, strong, weak)), (0.05, (special, special, weak)),
            (0.05, (weak, weak, weak)), (0.05, (special, strong, strong)))
    return sum(chance * plan(pos, drinks)[0] for chance, drinks in odds)


def worth_changing(value, other, cost, coins):
    """Whether another set is worth its price. Coins are capped at 999, so near the cap they are worth little."""
    rich = coins > 850
    needed = cost * (0.0003 if rich else 0.0012) + (0.01 if cost == 0 else 0.02 if rich else 0.05)
    return other - value > needed and cost + 60 <= coins
