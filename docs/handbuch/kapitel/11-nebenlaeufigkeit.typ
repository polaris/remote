#import "../../vorlage.typ": *

// The table of who touches what is longer than a page: let tables break.
#show figure.where(kind: table): set block(breakable: true)

= Nebenläufigkeit <kap-nebenlaeufigkeit>

`remote` legt keinen einzigen Thread an. Wie viele Threads arbeiten, entscheidet der Nutzer: Er ruft `io_context::run()` auf einem oder auf vielen Threads auf und bringt, wenn er will, einen Thread-Pool für blockierende Handler mit. Der Code muss in jedem dieser Fälle richtig sein. Dieses Kapitel zeigt, wie er das ohne Locks im Pfad eines Aufrufs schafft, an welchen Stellen es doch Locks und atomare Variablen gibt, und welche Garantien von Asio die Korrektheit tragen. Die Mechanik der einzelnen Bausteine steht in den Kapiteln über Verbindung, Sitzung, Client, Server, Peer und Streams; hier geht es um das, was sie gemeinsam haben: wer was auf welchem Thread berühren darf.

== Das Modell in drei Sätzen

+ *Was zu einer Verbindung gehört, lebt auf ihrem Strand:* die Sitzung mit ihren Tabellen der Aufrufe, die Verbindung mit Strom, Unpacker und Schreib-Queue, und die Handler, sofern sie nicht mit einem eigenen Executor registriert sind (@kap-server-executor). Verschiedene Verbindungen haben verschiedene Strands und laufen parallel, wenn mehrere Threads den `io_context` betreiben.
+ *Eine Operation beginnt auf dem Thread des Aufrufers, arbeitet auf dem Strand und endet auf dem Executor ihres Completion Handlers.* `async_compose` ruft die Implementierung von `async_call` und `stream::async_next` auf dem Thread des Aufrufers auf, sobald das Token die Operation anstößt; von dort wechselt sie mit `dispatch` auf den Strand der Verbindung (@kap-client-strandop) und am Ende auf den Executor des Handlers. Mit `co_await` ist der Thread des Aufrufers der der Coroutine, deren Executor auch der des Handlers ist; mit einem Callback oder `use_future` kann der Aufrufer auf einem beliebigen Thread laufen. Zwischen den Executoren wechselt die Operation nur mit `dispatch` und `post`, nie über geteilten Speicher ohne Ordnung.
+ *Locks gibt es nur, wo Threads ohne gemeinsamen Strand zusammenkommen:* beim Registrieren der Prozeduren eines Clients, in der Tabelle der Sitzungen eines Servers und zwischen den beiden Enden einer In-Memory-Pipe.

#figure(
  diagram(
    spacing: (5mm, 8mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node(enclose: (<io>, <sc>, <sa>, <s1>, <s2>), fill: hell(farbe.nutzer), stroke: 0.6pt + farbe.nutzer, inset: 6pt),
    node((2.25, 0), text(size: 8pt, weight: "bold")[`io_context`: Threads 1 bis n rufen `run()` auf], stroke: none, fill: none, name: <io>),
    node((0, 1), align(center)[Strand des Clients \ #klein[`client_impl`, seine Sitzung \ und Verbindung, Wiederverbinden]], fill: hell(farbe.client), stroke: 0.6pt + farbe.client, name: <sc>, width: 36mm),
    node((1.5, 1), align(center)[Strand des Servers \ #klein[Acceptor, `async_stop`]], fill: hell(farbe.server), stroke: 0.6pt + farbe.server, name: <sa>, width: 29mm),
    node((3, 1), align(center)[Strand Verbindung 1 \ #klein[Sitzung: `run`, \ `serve_request` …]], fill: hell(farbe.sitzung), stroke: 0.6pt + farbe.sitzung, name: <s1>, width: 29mm),
    node((4.5, 1), align(center)[Strand Verbindung 2 \ #klein[Sitzung: `run`, \ `serve_request` …]], fill: hell(farbe.sitzung), stroke: 0.6pt + farbe.sitzung, name: <s2>, width: 29mm),
    node((0, 2.4), align(center)[Executor eines Aufrufers \ #klein[Start und Ende \ von `async_call`]], fill: white, stroke: (paint: farbe.nutzer, dash: "dashed"), name: <ce>, width: 36mm),
    node((1.5, 2.4), align(center)[`std::mutex` \ #klein[`sessions_`, `stopped_`]], fill: hell(farbe.fehler), stroke: 0.6pt + farbe.fehler, name: <mx>, width: 29mm),
    node((3, 2.4), align(center)[Thread-Pool \ #klein[synchrone Handler mit \ eigenem Executor]], fill: white, stroke: (paint: farbe.nutzer, dash: "dashed"), name: <tp>, width: 29mm),
    node((4.5, 2.4), align(center)[Strand von `kv_store` \ #klein[Daten des Beispiels]], fill: white, stroke: (paint: farbe.nutzer, dash: "dashed"), name: <kv>, width: 29mm),
    edge(<sc>, <ce>, "<|-|>", klein[`dispatch`, `post`], label-side: left),
    edge(<sa>, <mx>, "-"), edge(<s1>, <mx>, "-"), edge(<s2>, <mx>, "-"),
    edge(<s1>, <tp>, "<|-|>", klein[`co_spawn`], label-side: left),
    edge(<s2>, <kv>, "<|-|>", klein[`co_spawn`], label-side: left),
  ),
  caption: [Die Strands eines Prozesses mit Client, Server und zwei Verbindungen. Jeder Strand läuft auf irgendeinem Thread des `io_context`, aber nie auf zwei gleichzeitig. Der Client hat einen Strand für sich, seine Sitzung und seine Verbindung; der Server einen für den Acceptor und einen je Verbindung. Darunter, was außerhalb dieser Strands liegt: der Executor eines Aufrufers, der Mutex des Servers, ein Thread-Pool mit eigenen Threads und der Strand eines Beispiels.],
) <abb-strand-karte>

Welche Objekte welchen Executor bekommen, zeigt @kap-architektur. Für die Nebenläufigkeit zählt eine Regel: Ein Objekt, das nur auf einem Strand berührt wird, braucht keinen weiteren Schutz. Ein Strand führt nie zwei Dinge gleichzeitig aus, und was er nacheinander ausführt, ist geordnet, auch wenn es auf verschiedenen Threads läuft.

== Wer berührt was

@tab-zugriff ordnet jeden geteilten Zustand seinem Schutz zu. Die meisten Zeilen nennen einen Strand. Die übrigen sind unveränderlich, atomar oder durch einen Mutex geschützt, und jede dieser Ausnahmen hat einen Grund.

#figure(
  table(
    columns: (1fr, 1fr, 1.15fr),
    table.header[Zustand][Wer ihn berührt][Geschützt durch],
    [Sitzung: `calls_`, `incoming_`, `in_flight_`, `read_gate_`, `draining_` …], [Leseschleife, Coroutinen der eingehenden Aufrufe, Schritte der Operationen], [Den Strand der Verbindung. Alle Memberfunktionen von `session` laufen nur dort.],
    [`connection`: Strom, Unpacker, Schreib-Queues], [Die Sitzung], [Den Strand der Verbindung. Abschlüsse des Stroms kommen dort an, auch wenn der Strom einen anderen Executor hat: das Lesen, weil die Coroutine auf dem Strand wartet, das Schreiben über `bind_executor`.],
    [`call_state`, `next_state`: die mit „strand“ markierten Felder], [Die Schritte der Operation], [Den Strand. Ergebnis und Fehler liest der Executor des Handlers erst nach dem Ende; die Übergabe per `dispatch` ordnet die Zugriffe.],
    [`stream_state`: empfangene Elemente, Kredit], [Sitzung, Schritte von `async_next`], [Den Strand. `open` und `close` gehen per `dispatch` dorthin.],
    [`strand_op_state::cancels_posted_`], [Nur der Executor des Handlers], [Nichts nötig.],
    [`strand_op_state::cancels_done_`], [Der Strand schreibt, der Executor des Handlers liest], [Ein `std::atomic` mit release und acquire.],
    [`incoming_call::cancelled`], [Der Strand setzt es, ein Handler liest es über `context::cancelled()`, auch auf einem Thread-Pool], [Ein `std::atomic<bool>`.],
    [Handler-Tabelle einer Seite], [Alle Sitzungen dieser Seite lesen gleichzeitig], [Unveränderlich, seit sie eingefroren ist: ein `shared_ptr<const handler_table>`. Gleichzeitiges Lesen ist kein Wettlauf.],
    [`client_impl::handlers_`, `shared_handlers_`], [`add_procedure`, `async_connect` und `attach` auf beliebigen Threads], [`handlers_mutex_`. `shared_handlers_` wird einmal geschrieben, bevor eine Verbindung an den Strand übergeben wird, und danach nur gelesen.],
    [`client_impl::session_`, `generation_`, `reconnecting_`, `closes_`, `retrying_`], [Coroutinen und Schritte des Clients, `close()` und `notify()` per `dispatch`], [Den Strand des Clients.],
    [`server_impl::handlers_`, `shared_handlers_`], [`add_procedure`, `start()`; danach alle Sitzungen], [Nur vor `start()` geschrieben. `started_`, ein `std::atomic<bool>`, veröffentlicht die Tabelle für `serve()` auf anderen Threads.],
    [`server_impl::sessions_`, `stopped_`], [Acceptor, `serve()`, das Ende jeder Sitzung, `stop()`, `async_stop()`], [Einen `std::mutex`.],
    [`server_impl::sessions_ended_`, Acceptor], [Annahmeschleife, `async_stop()`], [Den Strand des Servers.],
    [Zufallsgenerator der Wartezeiten], [Jeder Client, der einen Aufruf erneut sendet oder neu verbindet], [`thread_local`: ein Generator je Thread, kein Lock.],
    [`pipe_state` einer In-Memory-Pipe], [Die beiden Enden, meist auf verschiedenen Strands], [Einen `std::mutex`. Abschlüsse werden unter dem Lock entschieden und erst danach aufgerufen.],
    [`peer`, `context`, `stream`], [Der Nutzer, auf beliebigen Threads], [`peer` und `stream` gehen per `dispatch` auf den Strand; `context` liest nur Unveränderliches und das Atomic oben. Einen `stream` darf nur ein Thread zur Zeit benutzen.],
    [Zustand in Handlern], [Handler verschiedener Verbindungen; mit eigenem Executor auch Aufrufe derselben Verbindung], [Den Nutzer.],
  ),
  caption: [Wer welchen Zustand berührt und was ihn schützt.],
) <tab-zugriff>

=== Warum die Handler-Tabelle keinen Lock braucht

Ein Datenwettlauf liegt vor, wenn zwei Threads auf dieselbe Speicherstelle zugreifen, mindestens einer schreibt und keine happens-before-Beziehung die Zugriffe ordnet. Bei der Handler-Tabelle gibt es nach dem Start keine Schreibzugriffe mehr. Die Frage ist nur, ob jeder Leser die fertige Tabelle sieht.

*Server.* `add_procedure` schreibt nur vor `start()`. `start()` fügt die eingebauten Prozeduren hinzu (@kap-server-introspektion), verschiebt die Tabelle in einen `shared_ptr<const handler_table>` und setzt erst danach `started_`:

#auszug("src/server.cpp", "    void start() {", markiert: ("started_ = true;", "shared_handlers_ = "))

Zwei Wege führen von hier zu den Lesern. Die Annahmeschleife entsteht mit `co_spawn`, und diese Übergabe an einen Executor synchronisiert: Was der Thread vorher geschrieben hat, sieht jeder Thread, der die übergebene Arbeit ausführt. Der zweite Weg ist `serve()`, das ein anderer Thread aufrufen darf, sobald der Server läuft. Dafür ist `started_` ein `std::atomic<bool>`: Wer `true` liest, sieht auch alles, was vor dem Schreiben von `true` geschah, also die fertige Tabelle. Deshalb wird `started_` zuletzt gesetzt.

*Client.* Prozeduren registriert ein Client, bevor er verbindet, aber `add_procedure`, `async_connect` und `attach` dürfen auf verschiedenen Threads laufen. Deshalb schützt `handlers_mutex_` die Tabelle, solange sie wächst. `freeze_handlers()` friert sie unter demselben Mutex ein:

#auszug("src/client.cpp", "void client_impl::freeze_handlers() {")

`async_connect` und `attach` rufen `freeze_handlers()` auf dem Thread des Aufrufers auf und übergeben erst danach an den Strand. Dort liest `replace_session` den `shared_ptr` ohne Lock, für die erste Verbindung wie für jede, die der Client neu aufbaut. Das ist sicher, weil der einzige Schreibzugriff vor der ersten Übergabe liegt und keiner mehr folgt.

#vorsicht[Unveränderlich ist die Tabelle, nicht der Handler darin. Alle Sitzungen einer Seite rufen *dasselbe* Handler-Objekt auf, auch gleichzeitig. Ein Handler mit veränderlichem Zustand, etwa ein `mutable` Lambda mit einem Zähler, braucht eigenen Schutz, sobald mehr als ein Thread den `io_context` betreibt.]

== `dispatch`, `post` und die Reihenfolge

Methoden, die der Nutzer auf beliebigen Threads aufruft, müssen den Strand erst betreten. `client::close`, `client::notify`, `client::attach`, `peer::notify`, das Öffnen und Schließen eines Streams und das Schließen der Sitzungen eines Servers nutzen dafür `dispatch`: Läuft der Aufrufer schon auf dem Strand, geschieht die Arbeit sofort, sonst kommt sie in die Warteschlange des Strands. Mit `post` käme sie immer in die Warteschlange.

Bei `async_call` ist der Unterschied mehr als eine Frage der Geschwindigkeit. Die Operation betritt den Strand mit `dispatch` (#ort("include/remote/detail/strand_op.h", "void start_on_strand(Self &self, State &state) {")), und der Kommentar dort nennt den Grund: „so that what the operation sends goes out before anything that the caller sends afterwards“. Ruft ein Handler, der auf dem Strand seiner Verbindung läuft, die Gegenseite über einen Peer auf und schickt danach eine Benachrichtigung, dann läuft `begin_step` noch innerhalb von `async_call`, und die Anfrage liegt in der Schreib-Queue, bevor die Benachrichtigung dazukommt. Mit `post` stünde die Anfrage hinter allem, was der Handler bis zu seinem nächsten `co_await` sendet. Der Test „a call that a handler makes goes out before what the handler sends after it“ prüft genau das. Ruft ein Thread außerhalb des Strands `async_call` und danach `notify` auf, kommen beide in die Warteschlange des Strands, und ein Strand führt aus, was ihm übergeben wird, in der Reihenfolge der Übergabe. Auch dann bleibt die Reihenfolge erhalten.

#merke[Was ein Thread nacheinander an eine Verbindung schickt, geht in dieser Reihenfolge hinaus, ob Aufruf, Stream oder Benachrichtigung, und ob der Thread auf dem Strand läuft oder nicht.]

An drei Stellen ist `post` dagegen Pflicht:

- *Eine Operation, die sofort endet, darf nicht innerhalb ihrer Startfunktion abschließen.* Ein Aufruf ohne Verbindung scheitert ohne Wiederholungen schon in `begin_step`, und das kann, wie eben gezeigt, noch innerhalb von `async_call` laufen. Asio verspricht aber, einen Completion Handler nie in der Funktion aufzurufen, die die Operation startet. `begin_step` stellt deshalb den Rückweg per `post` hinten an. Es benutzt dafür den Strand und nicht den Executor des Handlers, denn der kann einer sein, der gar nicht einreihen kann, etwa einer, der alles sofort ausführt (Test „calls that fail right away do not complete before async_call returns“).
- *Abbrüche gehen auf den Strand.* Sie entstehen auf dem Executor des Handlers und dürfen den Zustand dort nicht anfassen (nächster Abschnitt).
- *Der Rückweg wartet auf weitergeleitete Abbrüche.* `return_after_cancellations` stellt ihn per `post` hinter sie.

== Ein Abbruch wechselt den Executor

Ein Abbruch kommt auf dem Executor des Completion Handlers an, denn wer ihn auslöst, tut das dort: Cancellation Slot und Signal sind nicht threadsicher, und der Test „cancellations that race with responses are safe“ nennt die Regel ausdrücklich („as Asio requires“). Der Zustand eines Aufrufs gehört aber dem Strand. Ein Abbruch muss also den Executor wechseln. Dabei darf der Zustand nicht verschwinden, solange ein weitergeleiteter Abbruch noch auf ihn zeigt: Gäbe der Executor des Handlers den Zustand frei, während auf dem Strand noch ein Abbruch wartet, griffe dieser später auf freigegebenen Speicher zu.

Wie die Weiterleitung gebaut ist, beschreibt @kap-client-strandop. Für die Nebenläufigkeit zählen zwei Zähler im Zustand, die auf verschiedenen Executoren leben:

#auszug("include/remote/detail/strand_op.h", "    /// Handler's executor: counts a cancellation that was posted to the strand.", bis: "    std::atomic<std::size_t> cancels_done_{0};", markiert: ("fetch_add", "memory_order_acquire"))

Der `cancellation_forwarder` im Slot der Operation stellt jeden Abbruch per `post` auf den Strand und zählt ihn in `cancels_posted_` (#ort("include/remote/detail/strand_op.h", "class cancellation_forwarder {")). Diesen Zähler berührt nur der Executor des Handlers; er braucht keinen Schutz. Auf dem Strand ruft der Abbruch `cancel()` des Zustands auf, dessen letzte Handlung `cancel_done()` ist: ein `fetch_add` mit release auf `cancels_done_`. Ist die Operation fertig und auf dem Executor des Handlers angekommen, vergleicht `cancels_pending()` die beiden Zähler. Stehen noch Abbrüche aus, geht die Operation per `post` ein weiteres Mal auf den Strand (#ort("include/remote/detail/strand_op.h", "bool return_after_cancellations(Self &self, State &state) {")). Weil der Strand in der Reihenfolge der Übergabe ausführt, sind alle Abbrüche gelaufen, wenn dieser `return_step` an die Reihe kommt. Erst danach gibt die Operation den Zustand frei. Das acquire beim Lesen von `cancels_done_` sorgt dafür, dass alles, was `cancel()` am Zustand getan hat, vor dem Freigeben sichtbar ist.

#figure(
  sequenz(
    (([Executor des Handlers], farbe.nutzer), ([Strand der Verbindung], farbe.sitzung)),
    (
      (none, none, [Start auf dem Thread des Aufrufers: `dispatch` auf den Strand]),
      (1, 1, [`begin_step`: Anfrage senden, auf den Timer warten], farbe.sitzung),
      (1, 1, [Antwort: `complete()`, dann `wait_step`], farbe.sitzung),
      (1, 0, [`return_step`: `dispatch` zum Executor des Handlers]),
      (0, 0, [Abbruch: `post` auf den Strand, posted = 1], farbe.nutzer),
      (0, 0, [`finish`: done = 0, posted = 1, also warten], farbe.fehler),
      (0, 1, [`post`: noch einmal `return_step`]),
      (1, 1, [`cancel()`: Aufruf schon fertig, done = 1], farbe.sitzung),
      (1, 1, [`return_step`], farbe.sitzung),
      (1, 0, [`dispatch` zurück]),
      (0, 0, [`finish`: Zustand frei, Handler gerufen], farbe.nutzer),
    ),
    breite: 7.6,
  ),
  caption: [Ein Abbruch, der sich mit der Antwort kreuzt. Die Antwort kam zuerst, der Aufruf gelingt. Der Zustand wird erst frei, nachdem der weitergeleitete Abbruch auf dem Strand gelaufen ist.],
) <abb-abbruch-kreuzt>

Nach dem Anstoßen führt nur noch der Executor des Handlers die Operation selbst aus. Das Ausführen leert ihren Cancellation Slot, und den kann ein Abbruch dort gerade benutzen. Die Schritte auf dem Strand tragen die Operation deshalb nur mit sich, ohne sie aufzurufen, und haben keinen eigenen Slot (#ort("include/remote/detail/strand_op.h", "class strand_step {")).

#entscheidung(
  [Weitergeleitete Abbrüche zählen, statt den Zustand zu teilen],
  lage: [Ein weitergeleiteter Abbruch braucht den Zustand der Operation auf dem Strand, während die Operation auf dem Executor des Handlers enden kann. Der Zustand ist mit dem Allocator des Handlers angelegt und muss frei sein, bevor der Handler läuft (@kap-lebensdauer-allocator).],
  optionen: [(a) Jeder weitergeleitete Abbruch hält den Zustand über einen `shared_ptr`. Dann lebt der Zustand womöglich über den Aufruf des Handlers hinaus. (b) Beide Seiten zählen die Abbrüche, und die Operation geht noch einmal über den Strand, solange einer aussteht.],
  wahl: [(b). Der Zustand hat genau einen Besitzer, die Operation, und wird an genau einer Stelle frei, in `finish`, nach allen Abbrüchen und vor dem Handler. Der zusätzliche Weg über den Strand fällt nur an, wenn sich ein Abbruch mit dem Ende kreuzt.],
  beleg: [#ort("include/remote/detail/strand_op.h", "bool cancels_pending() const noexcept {"); Tests „cancellations that race with responses are safe“ und „a cancellation that crosses the response runs before the call's state is freed“.],
)

Die beiden Tests nehmen dieses Zusammenspiel unter Last. „cancellations that race with responses are safe“ startet 3000 Aufrufe auf drei Threads, jeden auf einem eigenen Strand, auf dem auch sein Abbruch ausgelöst wird: sofort nach dem Start oder eine oder zwei Runden dieses Strands später. Jeder Aufruf muss entweder mit dem richtigen Ergebnis gelingen oder mit `operation_aborted` enden. „a cancellation that crosses the response runs before the call's state is freed“ erzwingt die Reihenfolge aus @abb-abbruch-kreuzt, indem es den Strand des Clients gezielt blockiert, bis die Operation fertig ist.

== Schleifen über Tabellen, während sich Einträge austragen <kap-nebenlaeufigkeit-fail>

Endet eine Verbindung, räumt `session::run` mit zwei Schleifen auf (@kap-sitzung-ende): `fail_pending_calls` weckt die eigenen Aufrufe, die noch auf eine Antwort warten, und `cancel_incoming_calls` bricht die Handler der Gegenseite ab. Die Geweckten laufen später weiter und können dabei die Tabellen berühren, über die die Schleifen laufen; die Handler der Gegenseite tragen sich sogar selbst aus `incoming_` aus. Aus einer `std::unordered_map` zu löschen, während eine Schleife über sie läuft, ist undefiniertes Verhalten, wenn die Schleife danach den gelöschten Iterator weiterzählt. Die beiden Schleifen schließen das auf zwei verschiedene Arten aus.

*Erst herausnehmen.* `fail_pending_calls` verschiebt die Tabelle in eine lokale Variable und läuft über diese:

#auszug("src/session.cpp", "void session::fail_pending_calls(const boost::system::error_code &reason) {", markiert: ("auto calls = std::move(calls_);",))

Über die lokale Tabelle läuft nur die Schleife; was immer ein Geweckter später mit `calls_` tut, etwa ein Stream, der Kredit gewähren will, oder ein Zustand, der zerstört wird, bevor er weiterlaufen konnte, trifft eine leere Tabelle. Das Herausnehmen hat zwei weitere Vorteile. Alle Nachrichten-IDs sind sofort frei, denn auf dieser Verbindung kommt keine Antwort mehr. Und die lokale Tabelle hält die Besitzer der Streams, bis jeder Stream sein Ende gesehen hat (@kap-streams-leser).

*Die Fortsetzung wird eingereiht.* `cancel_incoming_calls` läuft direkt über `incoming_`:

#auszug("src/session.cpp", "void session::cancel_incoming_calls() {")

`cancel()` löst das Signal aus, das an die Coroutine des Aufrufs gebunden ist, und Asio bricht die Operation ab, auf die der Handler gerade wartet. Die Coroutine setzt aber nicht sofort fort. Erst später verlässt sie `serve_request`, und ihr `scope_exit` trägt den Eintrag aus `incoming_` aus (#ort("src/session.cpp", "const boost::scope::scope_exit unregister")).

#figure(
  kind: image,
  grid(
    columns: (1fr, 1fr),
    column-gutter: 10pt,
    block(stroke: 0.6pt + farbe.sitzung, inset: 8pt, radius: 3pt, width: 100%)[
      #text(fill: farbe.sitzung, weight: "bold", size: 9pt)[`fail_pending_calls`: erst herausnehmen]
      #set text(size: 8pt)
      ```
      calls = move(calls_)   // calls_ leer
      bei 1: complete() → Queue [weck 1]
      bei 2: complete() → Queue [weck 1, 2]
      Ende: calls zerstört
      ── Strand frei, Queue läuft ──
      weck 1 → end_wait: done
      weck 2 → end_wait: done
      (wer calls_ sucht, findet nichts)
      ```
    ],
    block(stroke: 0.6pt + farbe.server, inset: 8pt, radius: 3pt, width: 100%)[
      #text(fill: farbe.server, weight: "bold", size: 9pt)[`cancel_incoming_calls`: eingereiht]
      #set text(size: 8pt)
      ```
      bei 7: cancel() → Queue [weck 7]
      bei 9: cancel() → Queue [weck 7, 9]
      Schleife endet, run() endet
      ── Strand frei, Queue läuft ──
      weck 7 → scope_exit: erase(7)
      weck 9 → scope_exit: erase(9)
      (setzte cancel() sofort fort: ++it
       auf gelöschtem Eintrag, undefiniert)
      ```
    ],
  ),
  caption: [Warum die beiden Schleifen am Ende einer Verbindung über ihre Tabellen laufen dürfen.],
) <abb-fail>

Die zweite Schleife stützt sich auf zwei Garantien, die ineinandergreifen. Erstens ruft Asio einen Completion Handler nie innerhalb der Funktion auf, die ihn auslöst, auch nicht beim Abbrechen. Zweitens läuft alles auf demselben Strand, und ein Strand führt nie zwei Dinge gleichzeitig aus. Die eingereihten Fortsetzungen können also frühestens beginnen, wenn die Schleife und `run()` um sie herum fertig sind. Dieselbe Technik nutzt `client_impl::close()` für die Aufrufe, die auf eine Wiederholung warten: Es bricht ihr Warten in einer Schleife über `retrying_` ab, und sie tragen sich erst aus, wenn sie wieder auf dem Strand laufen (#ort("src/client.cpp", "void client_impl::close() {")).

#erklaeren[Eine Lehrerin liest die Anwesenheitsliste vor und sagt jedem Kind, dass es nach Hause gehen darf. Gingen die Kinder sofort, strichen sie ihren eigenen Namen von der Liste, während die Lehrerin noch liest. Hier hören die Kinder die Ansage erst, wenn die ganze Liste vorgelesen ist. Bei den eigenen Aufrufen macht die Lehrerin es noch sicherer: Sie nimmt die Liste vom Brett und liest von ihrem eigenen Blatt.]

Dieselbe Garantie macht den Start eines Aufrufs einfach. `start_call` trägt den Aufruf ein und sendet die Anfrage, und gleich danach beginnt `begin_step`, auf den Timer zu warten, der als Signal dient (@kap-client-timer). Dazwischen kann keine Antwort ankommen, denn die Leseschleife läuft auf demselben Strand und kommt erst nach diesem Schritt an die Reihe. Ein `complete()`, das vor dem Warten käme, ginge sonst verloren: Abbrechen wirkt nur auf ein Warten, das schon läuft.

== Der Preis eines Strands

Ein Strand serialisiert alles auf einer Verbindung: das Lesen, das Schreiben und die Ausführung synchroner Handler. Ein synchroner Handler, der eine Sekunde rechnet oder blockiert, hält für diese Sekunde die Leseschleife seiner Verbindung an, und kein anderer Aufruf dieser Verbindung kommt voran. Er belegt außerdem einen Thread des `io_context`; laufen alle Threads in solchen Handlern, steht der ganze Prozess. Asynchrone Handler haben dieses Problem nicht, solange sie warten statt zu rechnen: Während ihres `co_await` ist der Strand frei.

Dafür kostet der Strand im Pfad eines Aufrufs fast nichts: kein Lock und kein atomarer Zähler je Nachricht, und die Tabellen der Sitzung sind gewöhnliche `std::unordered_map`. Für Handler, die wirklich blockieren müssen, gibt es seit 0.4.0 einen Ausweg, der den Strand nicht aufgibt.

#entscheidung(
  [Ein Strand je Verbindung statt Locks],
  lage: [Den Zustand einer Verbindung berühren die Leseschleife, das Schreiben, die Handler, die Operationen der Aufrufer und das Schließen, auf beliebigen Threads.],
  optionen: [(a) Ein Mutex um den Zustand jeder Verbindung. (b) Ein Strand für den ganzen Server. (c) Ein Strand je Verbindung.],
  wahl: [(c). Innerhalb einer Verbindung ist alles geordnet, ohne Lock; verschiedene Verbindungen laufen parallel. Der Preis: Ein blockierender synchroner Handler hält seine Verbindung an. Dafür gibt es Handler mit eigenem Executor.],
  beleg: [Klassenkommentar von `session` (#ort("include/remote/detail/session.h", "/// Not thread-safe: run() and all member functions must be called on the strand given to the")); Tests „blocking calls can be made from many threads“ und „synchronous handlers can run on a thread pool“.],
)

== Synchrone Handler auf einem Thread-Pool

Seit 0.4.0 nimmt `add_procedure` für synchrone Handler einen Executor, etwa den eines `boost::asio::thread_pool`. Wie das gebaut ist, beschreibt @kap-server-executor. Hier zählt, welcher Thread was tut:

#figure(
  sequenz(
    (([Strand der Verbindung], farbe.sitzung), ([Thread des Pools], farbe.nutzer)),
    (
      (0, 0, [`serve_request`: Argumente umwandeln], farbe.sitzung),
      (0, 1, [`co_spawn(executor, invoke(…))`]),
      (1, 1, [Handler läuft, blockiert höchstens diesen Thread], farbe.nutzer),
      (0, 0, [liest weiter, bedient andere Aufrufe], farbe.sitzung),
      (1, 1, [Ergebnis packen], farbe.nutzer),
      (1, 0, [Fortsetzung auf dem Strand]),
      (0, 0, [Antwort senden], farbe.sitzung),
    ),
    breite: 7.6,
  ),
  caption: [Ein synchroner Handler auf einem Thread-Pool. Umwandeln und Antworten bleiben auf dem Strand.],
) <abb-pool>

Daraus folgen vier Regeln, die der Nutzer kennen muss:

- *Der Handler muss threadsicher sein.* Er kann gleichzeitig mit sich selbst laufen, auch für zwei Aufrufe derselben Verbindung, denn die Verbindung wartet nicht mehr auf ihn. Der Klassenkommentar von `server` nimmt sie deshalb aus, wenn er sagt, dass die Handler einer Verbindung nie gleichzeitig laufen.
- *Er lässt sich nicht unterbrechen.* Der Cancellation Slot des Aufrufs wird nicht weitergegeben: Er würde auf dem Strand ausgelöst, während der Handler anderswo läuft. Der Handler kann aber `context::cancelled()` abfragen. Dahinter steht das Atomic `incoming_call::cancelled`, das der Strand setzt (Test „synchronous handlers on a thread pool see that their call was cancelled“).
- *Der Pool lebt länger als der Server und kürzer als der `io_context`.* Das Ergebnis geht zurück auf den Strand, also muss der Server noch da sein, wenn der Handler fertig wird, und der Strand muss noch laufen können. Die Test-Fixture deklariert deshalb `io`, `pool`, `server`, `client` in dieser Reihenfolge (#ort("tests/test_client_server.cpp", "asio::thread_pool pool{2};")).
- *Ein Generator darf nichts Threadgebundenes über ein `co_yield` halten.* Bei einer Stream-Prozedur mit eigenem Executor laufen der Handler und jeder Schritt seines Generators auf dem Pool, womöglich jedes Mal auf einem anderen Thread. Die Elemente werden vom Strand aus gesendet, und der Generator wird auf dem Strand zerstört. Ein `std::mutex`, der über ein `co_yield` hinweg gesperrt bleibt, würde womöglich auf einem anderen Thread freigegeben, als er gesperrt wurde.

Asynchrone Handler nehmen keinen Executor: `synchronous_handler_for` lässt die Überladung nur für Handler zu, die ihr Ergebnis direkt liefern. Ein asynchroner Handler blockiert ohnehin nicht und kann den Executor selbst wechseln, wie `kv_store` im nächsten Abschnitt zeigt.

#vorsicht[Ein Handler auf dem Strand seiner Verbindung darf nicht blockierend auf einen Aufruf über seinen Peer warten, etwa mit einem Future: Die Antwort kommt auf dem Strand an, den der blockierte Handler hält. Aus demselben Grund verklemmen sich laut ihrer Dokumentation `client::call()` und `stream::next()`, wenn ein Thread sie aufruft, der den Executor des Clients betreibt.]

== Gemeinsamer Zustand in Handlern <kap-nebenlaeufigkeit-kvstore>

Handler verschiedener Verbindungen können parallel laufen. Teilen sie Zustand, muss der Nutzer ihn schützen. Das Beispiel `kv_store` zeigt einen Weg, der zum Rest von `remote` passt: einen eigenen Strand für die Daten.

#auszug("examples/kv_store/kv_store.h", "class kv_store {", bis: "    boost::asio::awaitable<std::optional<std::string>> get(std::string key) const {")

Jede Methode gibt ein Awaitable zurück, das eine Lambda-Coroutine mit `co_spawn(strand_, …, use_awaitable)` auf dem Strand des Speichers ausführt. Ein Handler, der `co_await store.put(…)` aufruft, wechselt also auf den Strand des Speichers, arbeitet dort und kehrt danach auf den Strand seiner Verbindung zurück. Die `assert`-Zeilen prüfen das in Debug-Builds.

Die Lambdas fangen `this` und ihre Argumente per Wert. Fangende Lambda-Coroutinen sind sonst gefährlich, weil die Captures im Lambda-Objekt liegen und nicht im Frame (@kap-lebensdauer-coroutinen). Hier ist es sicher: `co_spawn` hält das Lambda-Objekt am Leben, bis die Coroutine fertig ist.

Der Server des Beispiels registriert Handler, die einfach das Awaitable des Speichers zurückgeben:

#auszug("examples/kv_store/kv_server.cpp", "        server.add_procedure(kv::put,", zeilen: 3)

Der Stresstest „kv_store is safe under concurrent access“ lässt acht Worker auf vier Threads je tausend Runden lang schreiben, lesen und löschen, auf eigenen und auf einem gemeinsamen Schlüssel. Unter ThreadSanitizer würde jeder ungeschützte Zugriff als Wettlauf gemeldet.

== Ein Wettlauf beim Zurückkehren

Der letzte Fund vor 0.4.0 zeigt, wie eng die Lebensdauer von Executoren und die Nebenläufigkeit zusammenhängen. Der Test „calls keep the executor of their completion handler busy“ bindet den Completion Handler eines Aufrufs an den Executor eines zweiten `io_context` namens `other`, den nur dieser Aufruf beschäftigt. `other.run_for()` soll genau so lange laufen, bis der Handler gelaufen ist. Danach endet der Test, und `other` wird zerstört.

Dass `other` überhaupt so lange Arbeit hat, sichert der Zustand des Aufrufs: `allocated_state` hält einen `executor_work_guard` auf den Executor des Handlers, solange die Operation läuft (@kap-lebensdauer-allocator). Die Lücke lag am Ende. Ein Aufruf oder das nächste Element eines Streams kehrt mit `dispatch` zu `other` zurück, auf einem Thread des Client-Strands. `dispatch()` reiht die Operation bei `other` ein und weckt danach noch die Bedingungsvariable von `other`. Zwischen diesen beiden Schritten konnte der Thread von `other` die Operation ausführen, den Zustand und damit den Arbeitsschutz freigeben, den Handler aufrufen und keine Arbeit mehr haben. `run_for()` kehrte zurück, der Test zerstörte `other`, und der Thread des Client-Strands steckte noch in `dispatch()`.

#figure(
  sequenz(
    (([Thread des Client-Strands], farbe.client), ([Thread von `other`], farbe.nutzer)),
    (
      (none, none, [vorher: kein Arbeitsschutz in `return_step`]),
      (0, 1, [`dispatch`: Operation eingereiht]),
      (1, 1, [`finish`: Zustand frei, Handler: `sum = 3`], farbe.nutzer),
      (1, 1, [keine Arbeit: `run_for()` kehrt zurück, `other` weg], farbe.fehler),
      (0, 0, [noch in `dispatch()`: weckt `other`], farbe.fehler),
      (none, none, [nachher: `make_work_guard` vor `dispatch`]),
      (0, 0, [Arbeitsschutz: `other` hat Arbeit], farbe.client),
      (0, 1, [`dispatch`: Operation eingereiht]),
      (1, 1, [`finish`: Zustand frei, Handler: `sum = 3`], farbe.nutzer),
      (0, 0, [`dispatch()` kehrt zurück, Schutz endet], farbe.client),
      (1, 1, [erst jetzt: `run_for()` kehrt zurück], farbe.nutzer),
    ),
    breite: 7.6,
  ),
  caption: [Der Wettlauf aus 237cb58 und seine Behebung.],
) <abb-rueckkehr>

ThreadSanitizer meldete den Wettlauf in der CI unter Linux, in genau diesem Test. Das Fenster ist schmal: Es öffnet sich nur, wenn der andere Thread die Operation ausführt und fertig wird, während der erste noch in `dispatch()` steckt. Die Behebung hält Arbeit auf dem Executor des Handlers, bis `dispatch()` zurückgekehrt ist, so wie Asio es für seine eigenen Operationen tut:

#auszug("include/remote/detail/strand_op.h", "struct return_step {", davor: 8, markiert: ("make_work_guard",))

Damit der Fund nicht wieder vom Zufall abhängt, gibt es einen zweiten Test, „calls keep the executor of their completion handler busy until they have left it“. Er benutzt einen `pausing_executor`, der in `execute()` nach dem Einreihen 50 Millisekunden schläft und mitzählt, ob ein Thread gerade darin ist (#ort("tests/test_client_server.cpp", "class pausing_executor {")). Ohne den Arbeitsschutz kehrt `run_for()` zurück, während der Thread noch schläft, und der Test schlägt fehl. Laut Commit zeigt der Benchmark keinen Unterschied.

#merke[Wer eine Operation an einen fremden Executor zurückgibt, hält Arbeit auf ihm, bis die Übergabe vollständig abgeschlossen ist, nicht nur bis die Operation eingereiht ist.]

== Mehrere Threads im Test

Die meisten Tests betreiben den `io_context` auf einem Thread und prüfen damit die Logik. Diese prüfen ausdrücklich das Zusammenspiel mehrerer Threads:

- „blocking calls can be made from many threads“: Zwei Threads betreiben den `io_context`, acht andere rufen gleichzeitig je hundertmal das blockierende `call()` auf. Das prüft den Übergang auf den Strand, das Vergeben der Nachrichten-IDs dort, die Futures und die Zuordnung der Antworten unter Last.
- „cancellations that race with responses are safe“ und „a cancellation that crosses the response runs before the call's state is freed“: Abbrüche über Executor-Grenzen, wie oben beschrieben.
- „calls keep the executor of their completion handler busy until they have left it“: der Wettlauf aus 237cb58.
- „synchronous handlers can run on a thread pool“ und „clients run synchronous handlers on a thread pool too“: Handler auf einem Pool, während die Verbindung weiterläuft.
- „kv_store is safe under concurrent access“: gemeinsamer Zustand hinter einem eigenen Strand.

Alle Tests laufen in der CI auch unter ThreadSanitizer, mit `TSAN_OPTIONS=halt_on_error=1`, damit schon der erste Fund den Lauf scheitern lässt. Wer nach einer Änderung lokal prüfen will, baut wie in @kap-werkzeuge beschrieben mit `REMOTE_SANITIZERS=thread` und lässt die Tests mehrmals laufen: Wettläufe zeigen sich nicht bei jedem Lauf.

#fragen(
  [Wie viele Threads legt `remote` an, und auf welchen Executoren laufen der Code einer Verbindung, ein Aufruf und ein synchroner Handler mit eigenem Executor?],
  [Welcher Zustand ist durch einen Strand geschützt, welcher durch einen Mutex, welcher durch ein Atomic, und welcher braucht gar keinen Schutz?],
  [Warum braucht die Handler-Tabelle nach dem Start keinen Lock, und warum setzt der Server `started_` erst zum Schluss?],
  [Warum betritt `async_call` den Strand mit `dispatch`, und was garantiert das einem Handler, der die Gegenseite aufruft und danach eine Benachrichtigung schickt?],
  [Wie kommt ein Abbruch vom Executor des Handlers auf den Strand, und warum zählt der Zustand die weitergeleiteten Abbrüche?],
  [Warum dürfen `fail_pending_calls` und `cancel_incoming_calls` über ihre Tabellen laufen, obwohl die Geweckten weiterlaufen und sich austragen? Welche zwei Techniken stecken dahinter?],
  [Was muss ein synchroner Handler leisten, der auf einem Thread-Pool läuft?],
  [Welchen Wettlauf fand ThreadSanitizer in 237cb58, und wie beseitigt ihn `return_step`?],
)
