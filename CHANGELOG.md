# Changelog

## [0.11.0](https://github.com/acramatte/zaimu-tomo/compare/v0.10.0...v0.11.0) (2027-01-02)


### Features

* add personalized Year in Review with admin-controlled notifications ([58f7da4](https://github.com/acramatte/zaimu-tomo/commit/58f7da40f2571f638582a8a462f8f35a445bdfd4))
* revamp color tokens and display type ([2b0096d](https://github.com/acramatte/zaimu-tomo/commit/2b0096d4fa5d676115df2e2b6886a179b951c9fe))


### Bug Fixes

* drop placeholder figures from the dashboard ([9a7ac92](https://github.com/acramatte/zaimu-tomo/commit/9a7ac9298d576b4ee53a1a262f227cca6e62482a))
* keep revamped headlines and amber labels readable ([1d7aba2](https://github.com/acramatte/zaimu-tomo/commit/1d7aba25a7463a346dab840a0b80de5287be4279))

## [0.10.0](https://github.com/acramatte/zaimu-tomo/compare/v0.9.0...v0.10.0) (2027-01-01)


### Features

* add PR Gate outcome telemetry, funnel report, and PR scoping guidance ([66bd709](https://github.com/acramatte/zaimu-tomo/commit/66bd709184f5e1c9f8d3733741bb20b84cdd7951))
* **datasets:** add --runs multi-run stability evaluation to extractor eval ([2e062cb](https://github.com/acramatte/zaimu-tomo/commit/2e062cb1455c539f9bafdbbdb01156c6cafa4dfa))
* **datasets:** add multi-run decision stability sweeps and OpenRouter cost coverage ([1b34ca1](https://github.com/acramatte/zaimu-tomo/commit/1b34ca17c689616d3a0ce35f9c3d6fbf5bee42f1))
* upgrade DecisionSpec to v3 and switch default decision backend to TypeSafe jev-1.16.0 @ 0.80 ([6970499](https://github.com/acramatte/zaimu-tomo/commit/697049904bccfa86c6cb994efeafc22b442a86f9))


### Bug Fixes

* **datasets:** keep local dataset builds outside temporary storage ([8c5e8cc](https://github.com/acramatte/zaimu-tomo/commit/8c5e8cc42d8d2614aba19aecd5687ab7ec4b9c67))
* **datasets:** validate run cohorts before eval and run replay passes sequentially ([50b0e56](https://github.com/acramatte/zaimu-tomo/commit/50b0e56dba82dd77162e21667a4b934dce6d681f))
* **prompts:** add invoice_number rule and clarify invoice_date in extract-invoice ([e5ab042](https://github.com/acramatte/zaimu-tomo/commit/e5ab0423f1b628ed289108d57a5e5aa79f00e42b))
* resolve all 13 PR Gate telemetry and outcome-report interrogation findings ([d90eda5](https://github.com/acramatte/zaimu-tomo/commit/d90eda5f88e7a2d91d7eb94f41230ed1b7e12de1))
* tighten PR Gate outcome signal windows, revert parsing, and stale SHA filtering ([0945d9c](https://github.com/acramatte/zaimu-tomo/commit/0945d9c5ddeb0209c28ebede9eec26cb5512e55a))

## [0.9.0](https://github.com/acramatte/zaimu-tomo/compare/v0.8.3...v0.9.0) (2026-12-31)


### Features

* **datasets:** add offline invoice extractor evaluation harness and CLI ([954144f](https://github.com/acramatte/zaimu-tomo/commit/954144f3e543a9c395313d7d65f1ae49eba2ffd8))
* **llm:** add offline invoice extraction hooks for evaluation ([16c42e0](https://github.com/acramatte/zaimu-tomo/commit/16c42e086ca15c87a25ebe25f36d226ed253b01f))

## [0.8.3](https://github.com/acramatte/zaimu-tomo/compare/v0.8.2...v0.8.3) (2026-12-30)


### Bug Fixes

* constrain invoice extractor issuer to name only ([209e585](https://github.com/acramatte/zaimu-tomo/commit/209e5854b0a08601d2f3c6a7770903d85e891c93))

## [0.8.2](https://github.com/acramatte/zaimu-tomo/compare/v0.8.1...v0.8.2) (2026-12-28)


### Bug Fixes

* bump mint to 1.12.2 for CVE-2026-155482 ([abb72e2](https://github.com/acramatte/zaimu-tomo/commit/abb72e2a3360641ae772ef288607c5cd6f35a5dc))
* bump tailwind to 0.5.3 to restore asset downloads ([40cb847](https://github.com/acramatte/zaimu-tomo/commit/40cb84731dfe3eb91716fac6ac8fac18308ee5f4))
* drop unused toml entry from mix.lock ([c8e8e6e](https://github.com/acramatte/zaimu-tomo/commit/c8e8e6e9bec5adec7ec18b8d3a2afe573cdda013))
* remove unfinished Budgets menu entry from sidebar ([5429a49](https://github.com/acramatte/zaimu-tomo/commit/5429a497fd64ac0c971286495324000b036941c8))

## [0.8.1](https://github.com/acramatte/zaimu-tomo/compare/v0.8.0...v0.8.1) (2026-12-18)


### Bug Fixes

* correct specs and dead clauses so nightly Dialyzer passes ([bdd76a1](https://github.com/acramatte/zaimu-tomo/commit/bdd76a19ee674eddabe2258c80aca506d92368ed))
* explain PR Gate review decisions with mode-aware, file-specific guidance ([dda5737](https://github.com/acramatte/zaimu-tomo/commit/dda5737cee6bff7e8c0b417837503363bdb4b07b))
* move dependency security audit off PR CI into nightly issue ([a392f20](https://github.com/acramatte/zaimu-tomo/commit/a392f200105f50220889b891828972b68dc42f50))
* upgrade oban_web to 2.13.4 to clear nightly audit advisories ([aed6e9b](https://github.com/acramatte/zaimu-tomo/commit/aed6e9bb32bfb1b2780a0e5105aaa794a551c1ff))

## [0.8.0](https://github.com/acramatte/zaimu-tomo/compare/v0.7.0...v0.8.0) (2026-12-16)


### Features

* add an inbox that walks through documents needing action ([6354c84](https://github.com/acramatte/zaimu-tomo/commit/6354c848b04e3988f533fda2949dd992c2811cbf))
* add Cloudflare Clef-2 replay provider to sweep_jev ([9161845](https://github.com/acramatte/zaimu-tomo/commit/9161845dcbe31291c30f2651e95518b1b3a8e38c))
* add hybrid blast-radius PR gate, Jev client, and deterministic guardrails ([8727e48](https://github.com/acramatte/zaimu-tomo/commit/8727e48cde8314908fda21ae2e41de0b982995f6))
* add Tier-2 path-matched semantic PR rubrics and critic task ([b59f386](https://github.com/acramatte/zaimu-tomo/commit/b59f386921ec9ebc98b3f035b2a6312fae177559))
* add unified decision benchmark, Gemini Decision 2, and direct PDF replay ([86fa13f](https://github.com/acramatte/zaimu-tomo/commit/86fa13f0ccb5539459c4d1408398dedbee943be1))
* make Cloudflare Clef-2 the default shadow verification backend ([005e7dc](https://github.com/acramatte/zaimu-tomo/commit/005e7dc6ff6e029c8120155c85c9f295d0119ca8))
* pin Jev to jev-1.14.0 and record the model that answered ([6e7cd89](https://github.com/acramatte/zaimu-tomo/commit/6e7cd89f196b3a1253156e4170307027ed31665e))
* read uploaded payslips into income months the user confirms ([33c13b7](https://github.com/acramatte/zaimu-tomo/commit/33c13b7b4fc224724d73fb480d25728cf74c0a01))
* show disposable income from manual payslips and mandatory charges ([780dc84](https://github.com/acramatte/zaimu-tomo/commit/780dc849d86945e5ee1c3bbd11a5cfebfe2d0fc2))
* upgrade prod verifier model from Muse Ember to Muse Ember 1.1 ([3caf113](https://github.com/acramatte/zaimu-tomo/commit/3caf1137eceaef10f53caa76651068d7423c1aa0))


### Bug Fixes

* bind PR gate decisions to verified CI and complete diff evidence ([b22d22b](https://github.com/acramatte/zaimu-tomo/commit/b22d22b5f8df46b6950ba24273e54ab1ae4c825a))
* bump postgrex to 0.23.1 and phoenix_live_view to 1.2.18 ([7569174](https://github.com/acramatte/zaimu-tomo/commit/7569174fdbb4194a1c8741383d004a53893fb880))
* confirm payslips only as reviewed and keep rereads whole ([ba5457b](https://github.com/acramatte/zaimu-tomo/commit/ba5457b13b78cf9e6c0d2332e76eeea7da2c51b9))
* keep edited income and posted charges consistent with what was saved ([ba38817](https://github.com/acramatte/zaimu-tomo/commit/ba38817ee7704ef438ede883eee8141e461c6d09))
* pull PostgreSQL from ECR Public in CI ([4092536](https://github.com/acramatte/zaimu-tomo/commit/4092536646d903cb7f2a68e808edd6a7086212d7))
* skip full CI for pull request title and description edits ([f72596c](https://github.com/acramatte/zaimu-tomo/commit/f72596c7573724bda5e15444ec602c17bd5ee591))


### Refactoring

* make config/runtime.exs the single source of truth for prod AI models ([9603c7f](https://github.com/acramatte/zaimu-tomo/commit/9603c7fe5e3f79b08d8fec41e7990b6f18296dd2))
* share decision replay and score only comparable predictions ([fa7698d](https://github.com/acramatte/zaimu-tomo/commit/fa7698d1c86af1d72019452e8889b0fbd3836c8e))

## [0.7.0](https://github.com/acramatte/zaimu-tomo/compare/v0.6.0...v0.7.0) (2026-12-15)


### Features

* add a live in-app notification inbox ([cc7cafc](https://github.com/acramatte/zaimu-tomo/commit/cc7cafc717a74deb9f2796e368d3251a91496551))


### Bug Fixes

* **deps:** bump phoenix_live_view to 1.2.17 for CVE-2026-147458 ([#190](https://github.com/acramatte/zaimu-tomo/issues/190)) ([ceae27c](https://github.com/acramatte/zaimu-tomo/commit/ceae27cdcabf3979236fd76c8ea76a547e30d99c))
* process drop zone batches larger than five files ([920a55e](https://github.com/acramatte/zaimu-tomo/commit/920a55e1a30da80ac82a2f2c6683c81992e931fb))

## [0.6.0](https://github.com/acramatte/zaimu-tomo/compare/v0.5.0...v0.6.0) (2026-12-12)


### Features

* add offline Jev review threshold calibration sweep ([7e661fa](https://github.com/acramatte/zaimu-tomo/commit/7e661facb33c8535dbe642352647ca745f54438a))
* align Jev Noul questions and add live replay to sweep_jev ([73b8c70](https://github.com/acramatte/zaimu-tomo/commit/73b8c70efcecff435abe05679ff8a7e607fcaab7))
* stamp prompt_version on TypeSafe Jev shadows and filter sweeps by revision ([#185](https://github.com/acramatte/zaimu-tomo/issues/185)) ([98dee5b](https://github.com/acramatte/zaimu-tomo/commit/98dee5b53492c09994b5b7837bb5220f3039bb74))


### Bug Fixes

* accept order/ticket/receipt IDs in Jev invoice_number check and report replay error breakdown ([39814d6](https://github.com/acramatte/zaimu-tomo/commit/39814d601b3e8e5dd22c0fbb1de0ac645d071ba4))
* bump phoenix_live_view to 1.2.16 for CVE-2026-144442 ([27ef4f0](https://github.com/acramatte/zaimu-tomo/commit/27ef4f0dcbca24577d5c026f227d9648fda3a3a3))
* pin OTP 28.5.0.10 and Elixir 1.20.5 in orb, CI, and Docker ([dba2de3](https://github.com/acramatte/zaimu-tomo/commit/dba2de341b19a373bd594a68cadc9898dc972860))
* swap NousResearch prod models and harden verifier structured output ([1eb41d9](https://github.com/acramatte/zaimu-tomo/commit/1eb41d949c21a81444418bc12aad9d17496e1c5a))
* update mint, hpax, phoenix, and decimal for security advisories ([0c75dbb](https://github.com/acramatte/zaimu-tomo/commit/0c75dbb1493b5b54f62f3f5b34c65fe0b9e79867))

## [0.5.0](https://github.com/acramatte/zaimu-tomo/compare/v0.4.0...v0.5.0) (2026-12-07)


### Features

* enable :os_mon host telemetry and LiveDashboard OS Data tab ([15a9ec8](https://github.com/acramatte/zaimu-tomo/commit/15a9ec8b1b0962217db75a056d56e72760f82b97))
* plot every balance snapshot on a date axis ([de638c1](https://github.com/acramatte/zaimu-tomo/commit/de638c169feb14a017383a1b466b028ac6411538))
* read CAMT.053 and CSV statement exports without OCR ([aa937ec](https://github.com/acramatte/zaimu-tomo/commit/aa937ec445d4df98a078545b13c8bf207765e407))


### Bug Fixes

* drop invalid :limit option from review_decisions migrations ([817893b](https://github.com/acramatte/zaimu-tomo/commit/817893b2944d95ab69a8d49e527b5bf0836e39e8))
* list invoices still in review under the journal's Not booked filter ([69c91f8](https://github.com/acramatte/zaimu-tomo/commit/69c91f8d08fac73812349385e92e49341b67ba34))
* widen review_decisions notes and rejection reason to 1000 chars ([ee97195](https://github.com/acramatte/zaimu-tomo/commit/ee9719509f4e608b021cd5b97c61ea844a6b6def))


### Refactoring

* close CSV failure grammar and enforce statement parser invariants ([e13f28e](https://github.com/acramatte/zaimu-tomo/commit/e13f28e67799106d21c78cec7a0e1362e4562442))
* prune unproven agent prose after blinded ablation eval ([778d1ea](https://github.com/acramatte/zaimu-tomo/commit/778d1ea22f475b512cc324c8c4fbe7618d26fbb6))

## [0.4.0](https://github.com/acramatte/zaimu-tomo/compare/v0.3.0...v0.4.0) (2026-12-02)


### Features

* add Oban Web dashboard for production job inspection ([6cc174b](https://github.com/acramatte/zaimu-tomo/commit/6cc174be695562c3b8a3bd3d2b8335563adb5f83))
* add production LiveDashboard and application telemetry ([33482b8](https://github.com/acramatte/zaimu-tomo/commit/33482b83ef75abec1338e3429dcfdd370cf41e3f))

## [0.3.0](https://github.com/acramatte/zaimu-tomo/compare/v0.2.1...v0.3.0) (2026-11-30)


### Features

* **accounts:** add current and credit card account types and share the upload store ([#137](https://github.com/acramatte/zaimu-tomo/issues/137)) ([95f5497](https://github.com/acramatte/zaimu-tomo/commit/95f549767aef37e3c136d2599f00044d8aa4b556))
* add a pure matcher for statement lines and journal entries ([f0a5d15](https://github.com/acramatte/zaimu-tomo/commit/f0a5d15269a77dda91bb3fa3457898d400437d9f))
* add canonical invoice dataset builder and CLI/Release export ([faad260](https://github.com/acramatte/zaimu-tomo/commit/faad260b5b79b71c9305716aafe731348ba878a1))
* add task-specific dataset exporters and Langfuse Datasets publisher ([c8dfb5e](https://github.com/acramatte/zaimu-tomo/commit/c8dfb5e46c60aa2454701d3e3af36d343f9f27da))
* persist extraction provenance, review feedback, and allow integer invoice amounts ([9a59a0f](https://github.com/acramatte/zaimu-tomo/commit/9a59a0fdae2f10a5e99e6c18170cba6dab443d25))
* reconcile statement lines against the journal ([f87d853](https://github.com/acramatte/zaimu-tomo/commit/f87d85398d66883744567582c5456bef1e1ee8ad))
* retry the extraction verifier as its own durable job ([22c7ddc](https://github.com/acramatte/zaimu-tomo/commit/22c7ddc43de5c700b11fc937d0bd35ae207edb6e))
* show statements and their lines ([3b4c27b](https://github.com/acramatte/zaimu-tomo/commit/3b4c27be640670f48c88a3bc2e7c6254f5ba0b74))
* **statements:** enforce statement invariants in Postgres ([37bf7b5](https://github.com/acramatte/zaimu-tomo/commit/37bf7b534519974197b03bcb31be0acc0c35f02b))
* **statements:** handle discarded extract jobs and trace statement runs ([f015bfb](https://github.com/acramatte/zaimu-tomo/commit/f015bfb3ab29e1979c61458e1c42e6ebeaa18026))
* **statements:** read one statement page with the extractor ([34e7295](https://github.com/acramatte/zaimu-tomo/commit/34e7295de6db3f1447db851f69d3b3ddb8762124))
* **statements:** store uploaded statements and extract lines with Oban ([f15164b](https://github.com/acramatte/zaimu-tomo/commit/f15164baad1e866425094dc134a7d3b2a10a41c5))


### Bug Fixes

* accept an invoice whose items give no reason for payment ([9888437](https://github.com/acramatte/zaimu-tomo/commit/9888437b85e4973b4216b674c8c6b795ca237ce5))
* copy the v2 invoice prompts into the local templates ([5d534e3](https://github.com/acramatte/zaimu-tomo/commit/5d534e343b393aa12d830db70658386a7692e1ac))
* resolve documentation and config/release drifts from audit ([#160](https://github.com/acramatte/zaimu-tomo/issues/160)) ([c99d2c3](https://github.com/acramatte/zaimu-tomo/commit/c99d2c361d308e2ab01b0a503ba57d7e50af54e6))
* stack statement lines on narrow screens ([a0db010](https://github.com/acramatte/zaimu-tomo/commit/a0db010c7283fb0f6a927908b43d1525f957a19a))
* **statements:** harden reconciliation queries, Matcher, PubSub, and backing UI ([136ecb0](https://github.com/acramatte/zaimu-tomo/commit/136ecb0436e261074d428e75e062e3b60d4ef18e))
* **statements:** harden statement pages, ProcessingRefresh, and failure descriptions ([4440d03](https://github.com/acramatte/zaimu-tomo/commit/4440d03a16e8d2c2f335a7961cac4180b9f69436))
* update phoenix, phoenix_live_view and db_connection for advisories ([77b06dd](https://github.com/acramatte/zaimu-tomo/commit/77b06dd862ceab24a716da9ec8c415f8ddd4fb3b))


### Refactoring

* **live:** model ProcessingRefresh as :idle | {:scheduled, ref} with on_tick/2 ([5d32ae0](https://github.com/acramatte/zaimu-tomo/commit/5d32ae0e25ac6553f0227ac73485fa709366b2d1))
* share the processing refresh between live pages ([215ae6d](https://github.com/acramatte/zaimu-tomo/commit/215ae6d8240ec2512022370b097d8f23b0f728fe))
* **statements:** tag credit rows explicitly as :credit in Reconciliation.backing ([b0b6365](https://github.com/acramatte/zaimu-tomo/commit/b0b6365b55c4d9453a48a0a0d83ca5b2d7d5999c))

## [0.2.1](https://github.com/acramatte/zaimu-tomo/compare/v0.2.0...v0.2.1) (2026-11-20)


### Bug Fixes

* cap extractor output explicitly and record finish reason in Langfuse ([9a43266](https://github.com/acramatte/zaimu-tomo/commit/9a432668d0e4cec5d824d6d6919bff22c9d80d20))
* give extractor calls a realistic timeout and stop duplicate retries ([8fa08f6](https://github.com/acramatte/zaimu-tomo/commit/8fa08f6823e4e0690a98594de0ba24303593440f))
* give the verifier a realistic timeout and cap its retries ([2f50494](https://github.com/acramatte/zaimu-tomo/commit/2f5049420b62083241aa07e9333499e020f033d5))
* tell users when the extraction service timed out ([d210247](https://github.com/acramatte/zaimu-tomo/commit/d210247a5341b71174be61a751abc445d6d0b418))

## [0.2.0](https://github.com/acramatte/zaimu-tomo/compare/v0.1.0...v0.2.0) (2026-11-17)


### Features

* add text search to the journal entries page ([d616905](https://github.com/acramatte/zaimu-tomo/commit/d61690514b444c1758e57234d2151fc689c6b4f7))
