#import "../../vorlage.typ": *

= Nebenläufigkeit <kap-nebenlaeufigkeit>

`remote` legt keinen einzigen Thread an. Wie viele Threads arbeiten, entscheidet der Nutzer, indem er `io_context::run()` auf einem oder auf vielen Threads aufruft. Der Code muss in beiden Fällen richtig sein. Dieses Kapitel zeigt, wie er das ohne Locks im Pfad einer Anfrage schafft, wo es doch einen Lock gibt, und an welcher Stelle eine Garantie von Asio die Korrektheit trägt.

== Das Modell in einem Satz

*Ein Strand je Verbindung, Coroutinen überall, kein Lock im Datenpfad.* Was zu einer Verbindung gehört, ihr Socket, ihr Unpacker, ihre Schreib-Queue und beim Client die Tabelle der wartenden Aufrufe, wird nur auf einem Strand berührt. Verschiedene Verbindungen haben verschiedene Strands und laufen parallel, wenn mehrere Threads den `io_context` betreiben.

#figure(
  diagram(
    spacing: (6mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node(enclose: ((0, 0), (4, 0)), align(top + left, text(size: 8pt, weight: "bold")[`io_context`: Threads 1 bis n rufen `run()` auf]), fill: hell(farbe.nutzer), stroke: 0.6pt + farbe.nutzer, inset: 8pt, name: <io>),
    node((0, 1), align(center)[Strand des Clients \ #klein[`transact`, `receive_responses`, \ `notify`, `close`]], fill: hell(farbe.client), stroke: 0.6pt + farbe.client, name: <sc>, width: 34mm),
    node((1.5, 1), align(center)[Strand des Acceptors \ #klein[Annahmeschleife]], fill: hell(farbe.server), stroke: 0.6pt + farbe.server, name: <sa>, width: 30mm),
    node((2.9, 1), align(center)[Strand Verbindung 1 \ #klein[`serve`, `handle_request` …]], fill: hell(farbe.server), stroke: 0.6pt + farbe.server, name: <s1>, width: 32mm),
    node((4.3, 1), align(center)[Strand Verbindung 2 \ #klein[`serve`, `handle_request` …]], fill: hell(farbe.server), stroke: 0.6pt + farbe.server, name: <s2>, width: 32mm),
    node((3.6, 2.1), align(center)[Strand von `kv_store` \ #klein[Daten des Beispiels]], fill: hell(farbe.nutzer), stroke: 0.6pt + farbe.nutzer, name: <kv>, width: 34mm),
    node((1.5, 2.1), align(center)[`connections_`, `stopped_` \ #klein[`std::mutex`]], fill: hell(farbe.fehler), stroke: 0.6pt + farbe.fehler, name: <mx>, width: 32mm),
    edge(<sa>, <mx>, "-"), edge(<s1>, <mx>, "-"), edge(<s2>, <mx>, "-"),
    edge(<s1>, <kv>, "-|>", klein[`co_spawn`]), edge(<s2>, <kv>, "-|>"),
  ),
  caption: [Die Strands in einem Prozess mit Client, Server und zwei Verbindungen. Jeder Strand läuft auf irgendeinem der Threads, aber nie auf zwei gleichzeitig.],
) <abb-strand-karte>

== Wer berührt was

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Zustand][Geschützt durch],
    [`client_impl::connection_`, `pending_calls_`], [Den Strand des Clients.],
    [`client_impl::next_msgid_`], [Ein `std::atomic` mit `relaxed`. Nur die Eindeutigkeit zählt; der Zähler veröffentlicht keine anderen Daten.],
    [Socket, Unpacker, Schreib-Queue einer `connection`], [Den Strand der Verbindung, der zugleich der Executor des Sockets ist.],
    [`server_impl::handlers_`], [Geschrieben nur vor `start()`, danach nur gelesen. Die Übergabe in `co_spawn` stellt die Ordnung her.],
    [`server_impl::connections_`, `stopped_`], [Einen `std::mutex`: Acceptor, jede Verbindung und `stop()` auf beliebigem Thread berühren sie.],
    [`server_impl::started_`], [Nichts. Nur vor dem Start benutzt; `add_procedure` und `start` gleichzeitig von zwei Threads aufzurufen ist ein Fehler des Nutzers.],
    [Zustand in Handlern], [Den Nutzer. Handler verschiedener Verbindungen können parallel laufen.],
  ),
  caption: [Wer welchen Zustand berührt und was ihn schützt.],
) <tab-zugriff>

=== Warum `handlers_` keinen Lock braucht

Ein Datenwettlauf liegt vor, wenn zwei Threads auf dieselbe Speicherstelle zugreifen, mindestens einer schreibt und keine happens-before-Beziehung die Zugriffe ordnet. Bei `handlers_` schreibt nur `add_procedure`, und das nur vor `start()`. `start()` übergibt die Annahmeschleife mit `co_spawn` an einen Executor. Diese Übergabe synchronisiert: Alles, was der Thread vor der Übergabe geschrieben hat, sieht jeder Thread, der die übergebene Arbeit ausführt. Alle Lesezugriffe geschehen in Arbeit, die direkt oder indirekt aus dieser Übergabe hervorgeht. Danach schreibt niemand mehr, also gibt es keinen Wettlauf.

=== `dispatch` und `post`

Methoden, die der Nutzer von beliebigen Threads aus aufruft, müssen den Strand erst betreten. `client_impl::notify`, `client_impl::close` und `server_impl::stop` nutzen dafür `dispatch`: Läuft der Aufrufer schon auf dem Strand, etwa in einer Coroutine des Clients, geschieht die Arbeit sofort, sonst kommt sie in die Warteschlange. Mit `post` käme sie immer in die Warteschlange. Beides wäre korrekt; `dispatch` spart im häufigen Fall einen Umweg.

`async_call` und `async_connect` betreten den Strand über `co_spawn(strand, …)`. Auch das ist eine Übergabe an den Executor.

== Schleife über die Tabelle, während Coroutinen sich austragen <kap-nebenlaeufigkeit-fail>

Diese Stelle ist die subtilste im ganzen Code. `fail_pending_calls` läuft über `pending_calls_` und ruft für jeden passenden Aufruf `complete()` auf. `complete()` bricht den Timer ab, auf den die Coroutine des Aufrufs wartet. Die Coroutine wacht auf, verlässt `transact`, und ihr `scope_exit` löscht ihren Eintrag aus `pending_calls_`.

Aus einer `std::unordered_map` zu löschen, während eine Schleife über sie läuft, ist undefiniertes Verhalten, wenn die Schleife danach den gelöschten Iterator weiterzählt. Die Frage ist also: *Wann* wacht die Coroutine auf?

#figure(
  grid(
    columns: (1fr, 1fr),
    column-gutter: 10pt,
    block(stroke: 0.6pt + farbe.fehler, inset: 8pt, radius: 3pt, width: 100%)[
      #text(fill: farbe.fehler, weight: "bold", size: 9pt)[Wenn `cancel()` sofort fortsetzte (tut Asio nie)]
      #set text(size: 8pt)
      ```
      Schleife bei Eintrag 1
        complete() → cancel()
          Coroutine 1 setzt jetzt fort
          scope_exit: erase(1)
      Schleife: ++it auf gelöschtem Eintrag
        → undefiniertes Verhalten
      ```
    ],
    block(stroke: 0.6pt + farbe.server, inset: 8pt, radius: 3pt, width: 100%)[
      #text(fill: farbe.server, weight: "bold", size: 9pt)[Was Asio garantiert: das Aufwecken wird eingereiht]
      #set text(size: 8pt)
      ```
      bei 1: cancel() → Queue [weck 1]
      bei 2: cancel() → Queue [weck 1, weck 2]
      Schleife endet, receive_responses endet
      ── Strand frei, Queue läuft ──
      weck 1 → erase(1)
      weck 2 → erase(2)
      ```
    ],
  ),
  caption: [Warum `fail_pending_calls` über die Tabelle laufen darf.],
) <abb-fail>

Zwei Garantien greifen ineinander. Erstens ruft Asio einen Completion Handler nie innerhalb der Funktion auf, die ihn auslöst, auch nicht in `cancel()`. Zweitens läuft alles auf demselben Strand, und ein Strand führt nie zwei Dinge gleichzeitig aus. Die eingereihten Fortsetzungen können also frühestens beginnen, wenn die Schleife und die ganze Leseschleife um sie herum fertig sind.

#erklaeren[Eine Lehrerin liest die Anwesenheitsliste vor und sagt jedem Kind, dass es nach Hause gehen darf. Gingen die Kinder sofort, strichen sie ihren eigenen Namen von der Liste, während die Lehrerin noch liest. Hier hören die Kinder die Ansage erst, wenn die ganze Liste vorgelesen ist.]

Dieselbe Garantie macht `transact` einfach: Zwischen dem Eintragen des Aufrufs und dem `co_await` auf den Timer kann keine Antwort dazwischenkommen, weil die Leseschleife auf demselben Strand läuft und erst nach dem `co_await` an die Reihe kommt.

== Der Preis eines Strands je Verbindung

Ein Strand serialisiert alles auf einer Verbindung: das Lesen, das Schreiben und die Ausführung *synchroner* Handler. Ein synchroner Handler, der eine Sekunde rechnet, hält für diese Sekunde die Leseschleife seiner Verbindung an, und keine andere Anfrage dieser Verbindung kommt voran. Außerdem belegt er einen Thread des `io_context`; laufen alle Threads in solchen Handlern, steht der ganze Prozess.

Asynchrone Handler haben dieses Problem nicht, solange sie warten statt zu rechnen: Während ihres `co_await` ist der Strand frei. Wer CPU-lastige Arbeit hat, gibt sie in einem asynchronen Handler an einen eigenen Pool ab und wartet auf das Ergebnis. `remote` könnte das künftig selbst anbieten (@kap-ausblick).

== Gemeinsamer Zustand in Handlern <kap-nebenlaeufigkeit-kvstore>

Handler verschiedener Verbindungen können parallel laufen. Teilen sie Zustand, muss der Nutzer ihn schützen. Das Beispiel `kv_store` zeigt einen Weg, der zum Rest von `remote` passt: einen eigenen Strand für die Daten.

#auszug("examples/kv_store/kv_store.h", "class kv_store {", bis: "    boost::asio::awaitable<std::optional<std::string>> get(std::string key) const {")

Jede Methode gibt ein Awaitable zurück, das eine Lambda-Coroutine mit `co_spawn(strand_, …, use_awaitable)` auf dem Strand des Speichers ausführt. Ein Handler, der `co_await store.put(…)` aufruft, wechselt also auf den Strand des Speichers, arbeitet dort und kehrt danach auf den Strand seiner Verbindung zurück. Die `assert`-Zeilen prüfen das in Debug-Builds.

Die Lambdas fangen `this` und ihre Argumente per Wert. Fangende Lambda-Coroutinen sind sonst gefährlich, weil die Captures im Lambda-Objekt liegen und nicht im Frame (@kap-lebensdauer-coroutinen). Hier ist es sicher: `co_spawn` hält das Lambda-Objekt am Leben, bis die Coroutine fertig ist.

Der Server des Beispiels registriert Handler, die einfach das Awaitable des Speichers zurückgeben:

#auszug("examples/kv_store/kv_server.cpp", "        server.add_procedure(kv::put,", zeilen: 3)

Der Stresstest `test_kv_store.cpp` lässt viele Worker auf mehreren Threads gleichzeitig schreiben, lesen und löschen, auf eigenen und gemeinsamen Schlüsseln. Unter ThreadSanitizer würde jeder ungeschützte Zugriff als Wettlauf gemeldet; die CI lässt ihn mit `halt_on_error=1` laufen.

== Mehrere Threads im Test

Die meisten Tests betreiben den `io_context` auf einem Thread und prüfen damit die Logik. Einige prüfen ausdrücklich das Zusammenspiel mit mehreren Threads:

- „blocking calls can be made from many threads“: Zwei Threads betreiben den `io_context`, acht andere rufen gleichzeitig je hundertmal das blockierende `call()` auf. Das prüft den atomaren Zähler, den Übergang auf den Strand, die Futures und die Zuordnung der Antworten unter Last.
- Der Stresstest von `kv_store` mit einem `io_context` auf mehreren Threads.

Alle Tests laufen in der CI auch unter ThreadSanitizer. Wer nach einer Änderung lokal prüfen will, baut wie in @kap-werkzeuge beschrieben mit `REMOTE_SANITIZERS=thread`.

#fragen(
  [Wie viele Threads legt `remote` an, und wer entscheidet über die Parallelität?],
  [Welche Daten schützt der Strand des Clients, welche ein Mutex, welche ein Atomic?],
  [Warum ist `handlers_` ohne Lock sicher, und welche Rolle spielt `co_spawn` dabei?],
  [Warum darf `fail_pending_calls` über `pending_calls_` laufen, obwohl die geweckten Coroutinen Einträge löschen?],
  [Was kostet ein synchroner Handler, der lange rechnet?],
  [Wie schützt `kv_store` seine Daten, und warum sind die fangenden Lambdas dort sicher?],
)
