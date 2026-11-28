# Audio sharing and copyright

Sources checked November 28, 2026. This assessment covers personal listening under Czech and EU law.

The feature is not inherently infringing: it can carry recordings you own all relevant rights to or material licensed for the intended use. Its legality depends on the source, licence, and audience. Wi-Fi proximity or encryption does not turn redistribution into personal use.

Sections 29–30 of the Czech Copyright Act set conditions for limited personal, noncommercial use and copying. Playback and transmission to others depend on the applicable rights and audience. Sections 43–44 separately protect technological measures and rights-management information. [Czech Copyright Act](https://e-sbirka.gov.cz/sb/2000/121)

EU Directive 2001/29/EC distinguishes reproduction from communication to the public. Its private-copying exception is conditional; it does not automatically authorize public transmission. Compressing a recording or extracting a video's soundtrack creates a further reproduction, so rights or an applicable exception are still needed. A temporary filename alone does not establish the temporary-copy exception. These are applications of Articles 2, 3, 5, and 6 to Medio's design. [Directive 2001/29/EC](https://eur-lex.europa.eu/legal-content/EN/ALL/?uri=CELEX%3A32001L0029).

The Court of Justice held that the private-copying exception cannot cover copies from unlawful sources. Buying a subscription is also not, by itself, permission to redistribute its catalogue. Check the actual licence. [ACI Adam, C-435/12, judgment and particularly paragraph 58](https://eur-lex.europa.eu/legal-content/EN/TXT/?uri=CELEX%3A62012CJ0435).

Medio's implementation reads ordinary local files and refuses assets marked as protected. It neither captures other apps' audio nor removes DRM. Compression affects only a temporary audio stream copy, retains available common metadata, and leaves the source untouched. These technical restrictions reduce misuse opportunities but cannot verify ownership, all licence terms, or whether a particular audience is legally private. Unprotected does not mean copyright-free.

For your own private listening, use lawfully sourced material within your rights or an applicable exception. For public listening, commercial use, distribution of copyrighted recordings, or a public product launch marketed around sharing third-party music, obtain a Czech copyright lawyer's review of the precise use and licences. Neither the sharing feature nor the compression option can be declared lawful in every situation from the code alone.

## Live-only receiver

The receiver no longer exposes a seekable full-file endpoint. It receives half-second chunks within a five-second recovery window, plus limited scheduling lookahead, and follows host pause/seek state. This limits on-demand retrieval, but is not DRM: a listener can still record a transmission. Replacing a file player with a live panel does not itself make transmission lawful or unlawful. Rights in reproduction and communication to the public, and the conditional temporary-copy exception, still apply. [EU Directive 2001/29/EC, Articles 2, 3 and 5](https://eur-lex.europa.eu/legal-content/EN/ALL/?uri=CELEX%3A32001L0029).
