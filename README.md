# Mfumo wa Usimamizi wa Parokia

Mfumo wa Parokia ya Mt. Aloyce Gonzaga – Minga (Jimbo Katoliki Singida). Unasimamia rejista ya waumini na familia, michango, miamala, risiti, ripoti, chat na huduma nyingine za parokia.

## Muundo wa mfumo

- Frontend: HTML, CSS na JavaScript.
- Backend: Node.js API inayoendeshwa kwenye server ya parokia.
- Database: PostgreSQL binafsi kwenye server ya iFastNet.
- Kurasa za browser hutumia API ya origin hiyo hiyo; hazina database password wala API keys za siri.
- Ruhusa za data zinadhibitiwa kwenye API na sera za PostgreSQL RLS.

## Kurasa kuu

| Kazi | Ukurasa |
|---|---|
| Mwanzo na vifurushi | `index.html` |
| Kuingia | `login.html` |
| Kuomba usajili wa familia | `register.html` |
| Dashibodi na huduma za parokia | `parish/index.html` |
| Risiti | `parish/receipt.html` |

## Kuendesha Node API

Weka variables za server zilizoelezwa kwenye [mwongozo wa deployment](docs/DEPLOYMENT.md), kisha:

```bash
npm install
npm start
```

Schema ya database na sera za RLS zinaweza kuzalishwa kutoka migrations:

```bash
npm run setup:ifastnet
npm run setup:ifastnet-rls
```

## Migrations na data

Migrations za schema zipo `database/migrations/` na `database/patches/`. Data halisi ya waumini na fedha haipaswi kuwekwa kwenye Git. Database mpya huanza bila rekodi za zamani; data huingizwa tena kwa utaratibu wa parokia.

Maelezo ya deployment, backup na usanidi wa server: [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).
