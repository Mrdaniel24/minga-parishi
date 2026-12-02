# Kuendesha mfumo wa Parokia

Mfumo wa production hutumia frontend ya parokia, Node.js API ya same-origin na PostgreSQL binafsi kwenye server ya iFastNet. Kurasa za browser hazijiunganishi moja kwa moja na PostgreSQL. Data zote hupitia API; API hutumia akaunti ya web yenye ruhusa zilizodhibitiwa na RLS. Akaunti ya database yenye mamlaka ya juu hubaki upande wa server kwa schema, migrations na huduma za akaunti.

## Kurasa na njia za data

- `index.html`: ukurasa wa mwanzo wa mfumo.
- `login.html`, `register.html`, `reset.html`: kuingia, maombi ya usajili na kubadili nenosiri.
- `parish/index.html`: dashibodi na kurasa za parokia; data hutumia `assets/js/parish-api-client.js`.
- `parish/receipt.html`: risiti na uhakiki wa malipo kupitia API.
- `/rest/v1`, `/auth/v1`, `/storage/v1` na `/api/*`: njia za ndani za Node API, si huduma za Supabase.

## Mazingira ya server

Weka vigezo hivi kwenye mazingira ya Node.js ya server. Usiviweke kwenye JavaScript ya browser, Git, au sehemu inayoonekana kwa wageni.

| Variable | Matumizi |
|---|---|
| `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `PGPASSWORD` | Muunganisho wa server wenye mamlaka kwa migrations na sehemu binafsi za auth |
| `WEB_PGHOST`, `WEB_PGPORT`, `WEB_PGDATABASE`, `WEB_PGUSER`, `WEB_PGPASSWORD` | Muunganisho wa API ya kurasa kwa database kupitia akaunti ya web yenye RLS |
| `WEB_AUTH_SECRET` | Kusaini token za session na viungo vya faili |
| `PORT` | Port ya Node.js, ikiwa hosting inahitaji port maalum |

Weka pia vigezo vya huduma zinazotumika kwa hiari: `CLOUDFLARE_ACCOUNT_ID` na `CLOUDFLARE_API_TOKEN` kwa AI; `SMS_PROVIDER`, `SMS_SENDER_ID` pamoja na credentials za Beem au NextSMS kwa SMS. Siri za huduma hizi zibaki server-side.

## Schema na migrations

Schema ya PostgreSQL iliyoandaliwa kwa server inapatikana `database/ifastnet_setup.sql`; sera za RLS ziko `database/ifastnet_rls.sql`. Zinazalishwa kutoka migrations na patches za mfumo kwa:

```bash
npm run setup:ifastnet
npm run setup:ifastnet-rls
```

Schema huwekwa mara moja kwenye database mpya kupitia endpoint ya ndani ya MCP bridge iliyoidhinishwa. Server hutumia `api/app-migrations.js` kuhifadhi na kufuatilia migrations salama wakati wa kuanza. Mabadiliko ya schema yafanywe kama migration mpya; usifute database wala kuingiza data za parokia ya zamani bila maelekezo mahsusi.

## Kuanza Node API

```bash
npm install
npm start
```

`server.js` hutumia PostgreSQL iliyosanidiwa kwenye mazingira ya server na kuanzisha migrations za app kabla ya kuanza kusikiliza maombi. Frontend na API viwekwe kwenye origin/domain moja ili session na maombi ya database yabaki kwenye njia salama ya ndani.

## Data na backups

Database mpya inaanza na muundo wa mfumo pekee; rekodi za parokia na watumiaji hujazwa upya kupitia mfumo. Tengeneza backups za PostgreSQL mara kwa mara na zihifadhi nje ya web root. Usihifadhi faili za data binafsi ndani ya Git.

## Ukaguzi wa kabla ya deployment

- Hakiki vigezo vya PostgreSQL vya server na web role.
- Hakiki kuwa `WEB_PGUSER` ni akaunti isiyo mmiliki wa tables na haitumii `BYPASSRLS`.
- Hakiki kuwa token, password na API keys hazipo kwenye frontend.
- Tumia Node.js inayotumika na hosting na uangalie application logs baada ya kuanza.
- Fanya ukaguzi wa kurasa baada ya deployment kwa akaunti yenye ruhusa zinazofaa.

Marekebisho ya sera, migrations, au mipangilio ya production yafanywe kwa backup ya karibuni na utaratibu wa kurejesha huduma.
