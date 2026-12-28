# Pukey Game MCP

A local Windows MCP bridge for *Drunken Goddess Reflux*. The AI plays from structured game state, with no screenshots needed. It supports in-place interactions, picture frame and soul options, changing drinks and rules, playing cards, returning after an inspection, choosing glasses, and discarding when over the hand limit.

You need to install the Steam version of the game yourself. This repository provides the bridge source code; the launch script downloads the required components from the official UE4SS release page and verifies them.

## Launch

You need Steam running and signed in, the game installed, and [uv](https://docs.astral.sh/uv/getting-started/installation/). uv finds or downloads Python 3.11 or newer and installs the dependencies pinned in `uv.lock`.

```powershell
uv sync --locked

# Replace with the folder opened by "Browse local files" in Steam
& .\start_pukey.ps1 -SteamGame 'D:\SteamLibrary\steamapps\common\PUKEY_GODDESS_SHOT_TRICK' -Visible -Width 1280 -Height 720
```

The script creates a copy of the game and a local communication folder under `work/`. The copy may still use your existing saves and Steam Cloud saves, and playing it saves progress according to the game's own rules.

## Connect an MCP client

Replace both paths below with the absolute path to your own copy of the repository.

```json
{
  "mcpServers": {
    "pukey-game": {
      "command": "uv",
      "args": [
        "run", "--locked", "--project", "C:/path/to/pukey-game-mcp",
        "python", "-X", "utf8", "C:/path/to/pukey-game-mcp/src/pukey_mcp.py", "mcp"
      ]
    }
  }
}
```

Read the rules with `get_strategy` first, then get the current state with `get_state`. Pass the returned `revision` and an action ID to `act`, and read the state again after each action. Decisions such as changing drinks, playing cards, choosing a glass and discarding also require a short `reason`, `risk` and `expected`. Intros and story scenes are skipped automatically when the game offers its own skip button.

`get_game_data` looks up the game's own reference data: drinks, cards by level, Femme's rules, souls, level limits, the odds of each drink set, and achievements with their conditions and your progress (hidden ones included). It is read from the running game, so it matches your game version and language, and a copy is kept in `work/game-data.json` for when the game is closed. The `mechanics` section adds rules learned in play that the game does not state, and `tactics` holds advice that worked. The `guide` section is different: it holds story progress and the conditions of the endings, collected from public guides in `src/game_guide.json`, and mostly not verified in play. The database covers the whole game, including parts you may not have reached yet. The same data is available from the command line with `uv run --locked python -X utf8 .\src\pukey_mcp.py data drinks`.

Changing the drinks or the rule can make things worse. The strategy first considers whether the current option is playable, then decides whether a redraw is worthwhile. This applies to free changes too.
Glasses are numbered from left to right as shown on screen. The same set of drinks keeps the same glass numbers during inspection and drinking.

- `rules` lists all active rules and their effects; `proposed_rules` lists the rules in the currently visible proposal.
- `cards` lists the hand with levels, thresholds and effects, also while a drink set or a rule is offered, so opening the hand view is not needed to decide.
- `key_pickup` appears when Femme gives the keys back after the third win on level 3. Take each key with its `pick_key_N` action. If the game does not react, `pick_status` becomes `ignored` and `key_enter` is offered instead.
- `coin_flip` distinguishes between spinning and the result. The side that lands is the one the animation shows when the coin is stopped. `stop_coin_flip` stops at once, while `stop_coin_flip_front` and `stop_coin_flip_back` wait for heads or tails. The game reacts only to a real key here, so these actions bring its window to the foreground and press Enter.
- If "Back to the Bar" appears after a draw, automatic play performs that action and reads the scene again.
- The in-game overlay only shows action captions. Round and turn information is still returned through MCP.

## Use DeepSeek directly

```powershell
uv run --locked python -X utf8 .\src\pukey_mcp.py play --steps 40 --goal 'Continue the drinking game from the current save'
```

The script reads the `DEEPSEEK_API_KEY` environment variable. If it is not set, the script asks for the key in the terminal with hidden input. This mode sends structured game state to the DeepSeek API. When you use MCP, the connected client decides which model to use.

Run `uv run --locked python -X utf8 .\src\pukey_mcp.py state` for a read-only check of the bridge state. Later parts of the game and different routes may contain screens that are not supported yet; `actions` lists the actions currently recognized.

## Play 99 Showdowns with the bot

`src/pukey_bot.py` plays 99 Showdowns in Hell on its own, without a model or network access. The mode is unlocked by the PARADISE LOST ending; start it once from the title screen yourself, and the bot continues it from there.

```powershell
uv run --locked python -X utf8 .\src\pukey_bot.py --minutes 30
```

Each turn `src/pukey_planner.py` tries every useful order of cards and glasses and picks the one with the best estimated chance to win. Between rounds the bot buys souls and, when its limit is high enough, pays to jump 5 or 10 rounds ahead. When a turn looks hopeless it returns to the title screen and starts the round again. It copies the mode's save to `work/challenge-backups/` before each round and never touches the story.

- Keep the game window visible. The coin and the title screen need real key presses, so the bot brings the window to the foreground for them.
- `--rounds N` stops in the bar after N rounds, and `--no-jumps` turns the paid jumps off.
- `--plan` only prints the plan for the current table and changes nothing in the game.
- The bot stops and prints the scene when it meets something it does not know. Run it again to continue from the same place.
