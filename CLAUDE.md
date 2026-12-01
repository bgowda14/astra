# Astra

- `server/astra_core/capabilities.md` is Astra's description of itself: Astra reads it when asked how it works. Whenever a change alters what Astra can do or how something works (voice, memory, devices, privacy, limits), update the matching section in the same change, in plain words with real numbers from the code.
- When starting work on Astra, check its open feature requests and questions (`open_questions` on the astra MCP server, or `00-Inbox/Questions-for-Claude.md` in the vault) and mention them. A finished feature request gets an `answer_question` saying what was built.
- Keep names, addresses and other household details out of the repo; they live in the server's `.env` and the vault.
