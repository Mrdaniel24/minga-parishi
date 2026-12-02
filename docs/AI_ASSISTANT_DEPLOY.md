# Msaidizi wa AI: mipangilio ya server

Endpoint ya `/api/ai-assistant` hutumia Cloudflare Workers AI na model `@cf/google/gemma-4-26b-a4b-it`.

## Vigezo vya Production

Kwenye mipangilio ya mazingira ya Node.js kwenye server ya parokia, ongeza:

| Jina | Aina | Thamani |
| --- | --- | --- |
| `CLOUDFLARE_ACCOUNT_ID` | Secret | Account ID ya Cloudflare |
| `CLOUDFLARE_API_TOKEN` | Secret | API token ya Cloudflare yenye ruhusa ya Workers AI |

Cloudflare's REST API quickstart currently asks for Account → Workers AI → **Read** and **Edit** permissions. Hifadhi token kwenye Vercel pekee; usiiweke kwenye faili za `assets/` au kwenye chat.

Baada ya kuhifadhi variables, anzisha upya huduma ya Node.js ili ipokee mipangilio mipya.

## Data na ruhusa

API inathibitisha session ya parokia na kusoma taarifa kutoka PostgreSQL ya server kwa ruhusa za mtumiaji aliyeingia. Inatumia web role yenye RLS; password ya database na token ya Cloudflare hubaki upande wa server. Inatuma muhtasari unaohitajika kwa swali kwa Cloudflare Workers AI na haihifadhi mazungumzo kwenye database ya parokia.
