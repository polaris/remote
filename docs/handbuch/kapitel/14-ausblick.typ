#import "../../vorlage.typ": *

= Grenzen und Ausblick <kap-ausblick>

`remote` ist vollständig in dem Sinn, dass alles, was es verspricht, gebaut, getestet und dokumentiert ist. Es hat aber bewusste Grenzen. Dieses Kapitel nennt sie und beschreibt, wie sich jede beheben ließe. Danach folgt eine Liste von Erweiterungen, geordnet nach Aufwand, mit dem C++-Thema, das jede berührt. Sie stammt aus dem Lernleitfaden „remote, Inside Out“ und ist mit dem Stand 0.3.0 abgeglichen.

== Bewusste Grenzen

=== Kein Gegendruck

Ein Server liest Anfragen, so schnell sie kommen, und startet für jede eine Coroutine. Ein Client, der schneller schickt, als er Antworten liest, lässt den Server Anfragen, Frames und Antworten puffern, ohne Schranke (@kap-lebensdauer). In der Praxis begrenzt TCP selbst das Senden des Clients erst, wenn der Server nicht mehr liest, und das tut er immer.

*Lösung:* Die Leseschleife zählt laufende Anfragen. Ab einer Obergrenze, etwa `options::max_in_flight`, wartet sie, bevor sie die nächste Nachricht liest. Jede fertige Anfrage weckt sie. Das Warten lässt sich mit demselben Muster bauen wie im Client, einem Timer als Signal, oder mit `experimental::channel`. Liest der Server nicht, füllt sich das Empfangsfenster von TCP, und der Client wird beim Senden gebremst. Ebenso nötig wäre eine Grenze für die Schreib-Queue.

=== Synchrone Handler blockieren ihre Verbindung

Ein synchroner Handler läuft auf dem Strand seiner Verbindung (@kap-nebenlaeufigkeit). *Lösung:* eine Option, synchrone Handler auf einem eigenen `thread_pool` auszuführen und das Ergebnis auf den Strand zurückzuholen, etwa mit `co_await co_spawn(pool, …, use_awaitable)`.

=== Kein TLS, nur TCP

`connection` arbeitet mit einem `tcp::socket`. *Lösung:* `connection` über einen Typ abstrahieren, der das Konzept `AsyncStream` erfüllt: `tcp::socket`, `ssl::stream<tcp::socket>`, ein Unix-Socket oder eine Pipe im Speicher für Tests. Ob das zur Übersetzungszeit (Template) oder zur Laufzeit (Typlöschung) geschieht, ist eine lehrreiche Abwägung: Ein Template zieht den Transport in die Header, eine Typlöschung kostet einen indirekten Aufruf je Operation.

=== Nur der Client fragt

Der Client verwirft Anfragen und Benachrichtigungen vom Server. *Lösung:* eine symmetrische `session`, die beides kann, Aufrufe senden und Handler ausführen. Die Schwierigkeit liegt im Besitz: Eine Session, die Handler hält, die wiederum die Session benutzen, baut leicht Zyklen aus `shared_ptr`.

=== Verengende Umwandlungen beim Binden

`add(1.5, 2)` übersetzt, weil `operator()` seine Parameter als `const Args &...` nimmt. *Lösung:* `operator()` als Template mit einem Concept, das nur Typen zulässt, die ohne Verengung in `Args` umwandelbar sind, etwa über die Prüfung `requires { Args{std::declval<T>()}; }`.

== Erweiterungen zum Lernen

Jeder Eintrag nennt das Thema, das man beim Bauen lernt. Die Liste folgt dem Lernleitfaden; erledigte Einträge sind markiert.

#let erledigt = text(fill: farbe.server, weight: "bold")[erledigt]
#let teilweise = text(fill: farbe.transport, weight: "bold")[teilweise]

#figure(
  table(
    columns: (1.3fr, 1.5fr, auto),
    table.header[Erweiterung][Was man lernt][Stand],
    table.cell(colspan: 3, text(weight: "bold")[Leicht]),
    [Allokationen von msgpack mit `unpack_limit` begrenzen], [Interna von msgpack, Tests auf Byte-Ebene], erledigt,
    [Doppelte Registrierung und zweites `start()` ablehnen], [Invarianten durchsetzen], erledigt,
    [Heterogene Suche in `handlers_`], [transparenter Hash, `string_view`-Lebensdauer], erledigt,
    [`std::formatter<remote::error>`], [`<format>` erweitern], [offen],
    [`error_condition`s wie „wiederholbar“], [Fehlercode gegen Fehlerbedingung], [offen],
    [`client` und `server` verschiebbar machen oder begründen, warum nicht], [Fünferregel, Zustand nach dem Verschieben], [begründet in @kap-architektur-pimpl],
    [Eingebaute Prozedur `remote.procedures`], [die eigene API benutzen], [offen],
    table.cell(colspan: 3, text(weight: "bold")[Mittel]),
    [Concepts statt `static_assert`], [`handler_for<H, Sig>`, Verengung ablehnen, Concepts gegen SFINAE], [offen],
    [Überlauf der msgid: Kopf der Anfrage auf dem Strand packen], [was auf welchem Thread läuft], teilweise,
    [Gegendruck: Lesen ab N laufenden Anfragen anhalten], [Flusskontrolle mit Coroutinen], [offen],
    [Schreibvorgänge bündeln, Scatter/Gather, mit Benchmark], [Pufferlebensdauer, gesammelte Ein- und Ausgabe], [offen],
    [`async_stop(token)`, das laufende Handler abwartet], [eigene Operationen mit Token schreiben], [offen],
    [optionaler Parameter `remote::context &` für Handler], [Verzweigen nach der Signatur zur Übersetzungszeit], [offen],
    [synchrone Handler auf einem `thread_pool`], [Executoren wechseln], [offen],
    [libFuzzer für `parse_message` und `receive`], [Fuzzing mit Sanitizern; hätte F1 gefunden], [offen],
    [`std::function` und `shared_ptr` ersetzen], [`std::move_only_function`, eigene Typlöschung mit kleinem Puffer], [offen],
    [Referenzen nur für große Werte], [Pufferlebensdauer in msgpack], erledigt,
    table.cell(colspan: 3, text(weight: "bold")[Schwer]),
    [Abbruch über die Leitung: Benachrichtigung `remote.cancel [msgid]`], [Cancellation Slots und Typen, `this_coro::cancellation_state`], [offen],
    [Transport über ein Concept `AsyncStream`], [TLS, Unix-Sockets; Polymorphie zur Übersetzungs- oder Laufzeit], [offen],
    [Bidirektionales RPC mit symmetrischer `session`], [Besitzzyklen, `weak_ptr`], [offen],
    [Ergebnisse als Strom, `procedure<stream<T>(Args...)>`], [eigener `promise_type`, asynchrone Generatoren], [offen],
    [Namen zur Übersetzungszeit, `procedure<"add", int(int, int)>`], [Klassentypen als NTTP, `fixed_string`, doppelte Namen ablehnen], [offen],
    [`async_compose` statt `co_spawn` in `async_call`], [zugeordneter Executor, Allokator und Cancellation Slot], [offen],
    [Automatisch neu verbinden, Wiederholung für idempotente Prozeduren], [Zustandsmaschinen in Coroutinen; `timed_out` heißt nicht „nicht ausgeführt“], [offen],
  ),
  caption: [Erweiterungen, geordnet nach Aufwand.],
)

Zum Überlauf der msgid: Version 0.3.0 verhindert die Verwechslung mit dem Fehler `msgid_in_use` (@kap-client-msgid). Die gründlichere Lösung, die ID erst auf dem Strand zu vergeben und dort eine freie zu wählen, verlangt, den Kopf der Anfrage dort zu packen. Das ist der Rest dieses Eintrags.

== Ein Lernpfad

+ Den Code in der Reihenfolge der Tour lesen (`docs/tour/tour.typ`).
+ Den Weg eines Aufrufs aus dem Gedächtnis zeichnen, mit den vier Arten, wie der Timer aufwacht (@tab-timer).
+ Die Verständnisfragen aller Kapitel laut beantworten, bis keine Antwort mehr nachgeschlagen werden muss.
+ Fehlerbedingungen, Concepts, Gegendruck und Abbruch über die Leitung bauen. Zusammen berühren sie fast jedes Konzept im Code.

#fragen(
  [Wie ließe sich Gegendruck einbauen, und an welcher Stelle würde der Client ihn spüren?],
  [Welche Abwägung steckt in einer Abstraktion des Transports über ein Template oder über Typlöschung?],
  [Warum ist die gründliche Lösung für den Überlauf der msgid aufwendiger als der Fehler `msgid_in_use`?],
)
