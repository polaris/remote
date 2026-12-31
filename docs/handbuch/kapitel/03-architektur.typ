#import "../../vorlage.typ": *

= Architektur <kap-architektur>

Dieses Kapitel zeigt, wie `remote` gegliedert ist: welche Schichten es gibt, welche Objekte zur Laufzeit existieren, wem was gehört, wer auf welchem Executor läuft und wie die Header voneinander abhängen. Die Abläufe in den Schichten beschreiben die folgenden Kapitel.

== Die Schichten <kap-architektur-schichten>

#figure(
  block(width: 100%)[
    #set text(size: 8.5pt)
    #let kasten(body, fill: white, stroke: 0.6pt + luma(120)) = block(width: 100%, height: 100%,
      fill: fill, stroke: stroke, inset: 4pt, radius: 2pt, align(center + horizon, body))
    #let titel(body) = grid.cell(colspan: 12, align(left, text(weight: "bold", body)))
    #grid(
      columns: (1fr,) * 12,
      rows: (5mm, 10mm, 5mm, 12mm, 5mm, 12mm, 5mm, 12mm, 5mm, 12mm, 5mm, 12mm, 5mm, 9mm),
      gutter: 3pt,
      titel[Nutzercode],
      grid.cell(colspan: 6, kasten(fill: hell(farbe.nutzer))[gemeinsamer Header mit `procedure`-Objekten]),
      grid.cell(colspan: 3, kasten(fill: hell(farbe.nutzer))[Aufrufer]),
      grid.cell(colspan: 3, kasten(fill: hell(farbe.nutzer))[Handler]),
      titel[Typisierte API (`procedure.h`, `stream.h`, `generator.h`, `context.h`, `introspection.h`)],
      grid.cell(colspan: 6, kasten(fill: hell(farbe.api))[`procedure<"name", R(Args...)>`, `invocation<R>`, `service` \ #klein[Name und Signatur im Typ, Argumente sofort serialisieren]]),
      grid.cell(colspan: 3, kasten(fill: hell(farbe.stream))[`stream<T>`, `generator<T>`]),
      grid.cell(colspan: 3, kasten(fill: hell(farbe.sitzung))[`context`, \ `remote::procedures`]),
      titel[Endpunkte (`client.h`, `server.h`, `peer.h`)],
      grid.cell(colspan: 4, kasten(fill: hell(farbe.client))[`client` → `client_impl` \ #klein[Strand, wiederholen, wiederverbinden]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.server))[`server` → `server_impl` \ #klein[annehmen, Sitzungen, stoppen]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.sitzung))[`peer` \ #klein[schwacher Verweis auf eine Sitzung]]),
      titel[Operationen (`detail/call.h`, `detail/stream_state.h`, `detail/strand_op.h`, `detail/retry.h`)],
      grid.cell(colspan: 4, kasten(fill: hell(farbe.client))[`call_op`, `call_state` \ #klein[ein Aufruf, mit `pending_call`]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.stream))[`next_op`, `stream_state` \ #klein[ein gelesener Stream]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.client))[Schritte aus `strand_op.h`, \ `retry_policy`]),
      titel[Sitzung (`detail/session.h`, `detail/handler.h`)],
      grid.cell(colspan: 8, kasten(fill: hell(farbe.sitzung))[`session` \ #klein[ausgehend: `calls_`, Nachrichten-IDs · eingehend: `incoming_call` · Gegendruck · Abbruch · Auslaufen]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.server))[Handler-Tabelle \ #klein[Typlöschung, `unique_function`]]),
      titel[Transport und Protokoll (`detail/connection.h`, `detail/any_stream.h`, `transport.h`, `pipe.h`, `detail/protocol.h`)],
      grid.cell(colspan: 4, kasten(fill: hell(farbe.transport))[`connection` \ #klein[Nachrichten lesen, Grenzen, sammelndes Schreiben]]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.transport))[`any_stream`, `async_stream`, \ In-Memory-Pipe]),
      grid.cell(colspan: 4, kasten(fill: hell(farbe.protokoll))[`protocol` \ #klein[zerlegen, Köpfe packen, Fehlerobjekte]]),
      titel[Grundlage],
      grid.cell(colspan: 6, kasten[Boost.Asio: Sockets, Strands, Coroutinen, Timer, `async_compose`]),
      grid.cell(colspan: 3, kasten[msgpack-cxx]),
      grid.cell(colspan: 3, kasten[`error.h`: Fehlercodes]),
    )
  ],
  kind: image,
  caption: [Die Schichten. Oben, was der Nutzer sieht; unten, worauf alles steht. Client und Server teilen sich alles ab der Schicht der Operationen.],
) <abb-schichten>

- *Typisierte API.* Was der Nutzer in die Hand nimmt. `procedure` und `invocation` sind reine Werttypen ohne Ein- und Ausgabe: Sie tragen die Signatur im Typ und serialisieren Argumente. `stream<T>` und `context` sind Griffe auf Zustand weiter unten, `generator<T>` ist der Rückgabetyp eines Stream-Handlers, `remote::procedures` eine Prozedur wie jede andere.
- *Endpunkte.* `client` und `server` legen Sitzungen an und besitzen die Handler-Tabelle ihrer Seite. Der Client verbindet sich, wiederholt Aufrufe und verbindet sich neu; der Server nimmt Verbindungen an und stoppt sie, auch sanft. `peer` ist der Endpunkt, den ein Handler sieht: ein schwacher Verweis auf die Sitzung, über die sein Aufruf kam.
- *Operationen.* `async_call` und `async_next` sind mit `async_compose` gebaute Operationen (@kap-grundlagen-compose). Ihr Zustand, `call_state` oder `stream_state`, lebt vom Start bis kurz vor dem Abschluss; die Schritte, mit denen sie zwischen dem Executor des Handlers und dem Strand wechseln, stehen in `strand_op.h` (@kap-client-strandop).
- *Sitzung.* Eine Verbindung, von einem ihrer Enden gesehen. Sie vergibt Nachrichten-IDs, ordnet Antworten zu, startet für eingehende Aufrufe die Handler, begrenzt sie und bricht sie ab. Es gibt nur eine Klasse für beide Enden; Client und Server unterscheiden sich nur darin, wie sie Sitzungen anlegen (@kap-sitzung).
- *Transport und Protokoll.* `connection` macht aus einem Bytestrom einen Strom von msgpack-Nachrichten und schreibt ausgehende Nachrichten gesammelt. `any_stream` versteckt, ob dieser Bytestrom ein TCP-Socket, ein Unix Domain Socket, ein TLS-Strom oder eine In-Memory-Pipe ist (@kap-verbindung). `protocol` übersetzt zwischen msgpack-Objekten und Nachrichten (@kap-protokoll). Keines davon weiß etwas von Prozeduren oder Typen.
- *Grundlage.* Asio für Ein- und Ausgabe und Nebenläufigkeit, msgpack-cxx für das Format, `error.h` für die Fehlercodes, die alle Schichten nutzen.

Die Schichten sind keine strenge Hierarchie, und der Code tut nicht so, als wären sie es. Drei Stellen verdienen einen Blick:

- *Operationen kennen den Client.* Das Ziel eines Aufrufs, `call_target`, ist entweder ein `shared_ptr<client_impl>` oder ein `weak_ptr<session>`. Beim Client fragt der Aufruf vor jedem Versuch nach der aktuellen Sitzung, denn nach einem Wiederverbinden ist es eine andere; und er meldet sich beim Client an, wenn er auf eine Wiederholung wartet, damit `close()` das Warten beenden kann (@kap-client-wiederholen).
- *Die Sitzung kennt die Operationen nicht.* Sie kennt nur `pending_call`, eine kleine Struktur mit einem Timer und dem Platz für das Ergebnis, und verweist per Adresse darauf. Kommt die Antwort, bricht sie den Timer ab; das weckt die wartende Operation, ohne dass die Sitzung weiß, wer wartet (@kap-client-timer).
- *Die API greift nach unten durch.* `context` verweist auf den `incoming_call` in der Sitzung, `peer` auf die Sitzung selbst, `stream<T>` auf einen `stream_state`. Das sind Griffe, keine Abkürzungen: Sie geben dem Nutzer genau das, was er braucht, und nichts von der Sitzung sonst.

Die Trennung zwischen Transport und Protokoll hat einen praktischen Grund: `protocol` lässt sich ohne Netz testen. `test_protocol.cpp` packt und zerlegt Nachrichten nur im Speicher, und ein Harness füttert die Funktionen mit zufälligen Bytes (@kap-werkzeuge-fuzzing).

== Komponenten und Dateien

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Komponente][Aufgabe][Dateien],
    [`procedure`, `invocation`, `service`], [Signatur im Typ, Argumente sofort serialisieren, Concepts für Typen.], [`procedure.h`],
    [`client`, `client_impl`], [Verbinden, Aufrufe starten, Streams öffnen, Wiederholung, Wiederverbinden.], [`client.h`, `client.cpp`],
    [`server`, `server_impl`], [Handler registrieren, Verbindungen annehmen, Ströme bedienen, stoppen.], [`server.h`, `server.cpp`],
    [`peer`, `context`], [Die andere Seite eines Handlers; was ein Handler über seinen Aufruf erfährt.], [`peer.h`, `context.h`, `peer.cpp`, `context.cpp`],
    [`call_op`, `call_state`, `pending_call`], [Ein ausgehender Aufruf als Asio-Operation; Fristen.], [`detail/call.h`, `call.cpp`],
    [`strand_op`], [Bausteine für Operationen auf zwei Executoren.], [`detail/strand_op.h`],
    [`retry_policy`], [Wie oft erneut gesendet wird, Wartezeiten mit Zufallsanteil.], [`detail/retry.h`, `retry.cpp`],
    [`stream`, `generator`, `stream_state`], [Lesende Seite eines Streams, Generator der schreibenden Seite.], [`stream.h`, `generator.h`, `detail/stream_state.h`, `stream.cpp`],
    [`session`, `incoming_call`], [Eine Verbindung von einem Ende aus: Aufrufe in beide Richtungen, Gegendruck, Abbruch, Auslaufen.], [`detail/session.h`, `session.cpp`],
    [Typlöschung, `handler_table`], [Handler beliebigen Typs hinter einer einheitlichen Signatur.], [`detail/handler.h`, `detail/unique_function.h`],
    [Introspektion], [Den Handler von `remote::procedures` registrieren.], [`introspection.h`, `introspection.cpp`],
    [`connection`], [Nachrichten aus dem Bytestrom lösen, Grenzen prüfen, sammelndes Schreiben.], [`detail/connection.h`, `connection.cpp`],
    [`any_stream`, `async_stream`], [Typlöschung für Byteströme, das Concept dazu, Listen von Puffern.], [`detail/any_stream.h`, `transport.h`, `detail/buffers.h`],
    [In-Memory-Pipe], [Ein Paar verbundener Ströme im Speicher.], [`pipe.h`, `pipe.cpp`],
    [`protocol`], [Nachrichten zerlegen, Köpfe packen, Fehlerobjekte deuten.], [`detail/protocol.h`, `protocol.cpp`],
    [Ergebnisse umwandeln], [Ein Ergebnis oder Element in den deklarierten Typ, sonst `invalid_result`.], [`detail/result.h`],
    [`options`], [Grenzen, Zeitgrenze, Wiederholung, Wiederverbinden, Gegendruck, Fenster.], [`options.h`],
    [`error`, `condition`], [Fehlercodes, Bedingungen und ihre Kategorien.], [`error.h`, `error.cpp`],
  ),
  caption: [Komponenten.],
) <tab-architektur-komponenten>

== Das Objektmodell zur Laufzeit <kap-architektur-objekte>

Die beiden folgenden Abbildungen zeigen, welche Objekte zur Laufzeit existieren und wer wen am Leben hält. @abb-objekte zeigt einen verbundenen Client mit einem Aufruf und einem Stream, @abb-objekte-server einen Server mit einer Verbindung, auf der gerade ein Aufruf bearbeitet wird. Durchgezogene Pfeile sind besitzend (`std::shared_ptr` oder Besitz eines Objekts), gestrichelte nicht besitzend (`std::weak_ptr` oder roher Zeiger). Gestrichelte Kästen sind Coroutinen und Operationen; was sie besitzen, liegt in ihrem Frame oder in ihrem Completion Handler.

#figure(
  diagram(
    spacing: (9mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`call_op`* \ #klein[Operation, mit dem \ Completion Handler]], name: <op>, fill: hell(farbe.client), stroke: (paint: farbe.client, dash: "dashed"), width: 34mm),
    node((0, 1.6), align(center)[*`call_state`* \ #klein[mit `pending_call`, \ Allocator des Handlers]], name: <cs>, fill: hell(farbe.client), width: 34mm),
    node((1.5, 0), align(center)[*`client`* \ #klein[Griff des Nutzers]], name: <cl>, fill: hell(farbe.nutzer), width: 32mm),
    node((1.5, 1), align(center)[*`client_impl`* \ #klein[Strand, Handler-Tabelle]], name: <ci>, fill: hell(farbe.client), width: 32mm),
    node((1.5, 2.2), align(center)[*`session`* \ #klein[`calls_`, `incoming_`]], name: <se>, fill: hell(farbe.sitzung), width: 32mm),
    node((1.5, 3.4), align(center)[*`connection`* \ #klein[mit `any_stream`]], name: <co>, fill: hell(farbe.transport), width: 32mm),
    node((3, 0), align(center)[*`stream<T>`* \ #klein[Griff des Nutzers]], name: <st>, fill: hell(farbe.nutzer), width: 32mm),
    node((3, 1.6), align(center)[*`stream_state`* \ #klein[mit `pending_call` \ und `stream_buffer`]], name: <ss>, fill: hell(farbe.stream), width: 32mm),
    node((0, 3.2), align(center)[*`session::run`* \ #klein[Coroutine. Ihr Completion \ Handler hält `client_impl` \ und `session`]], name: <run>, fill: hell(farbe.sitzung), stroke: (paint: farbe.sitzung, dash: "dashed"), width: 38mm),
    edge(<cl>, <ci>, "-|>", klein[`impl_`], label-side: left),
    edge(<ci>, <se>, "-|>", klein[`session_`], label-side: left),
    edge(<se>, <co>, "-|>", klein[`conn_`], label-side: left),
    edge(<op>, <cs>, "-|>", bend: 25deg, klein[`state_`], label-side: left),
    edge(<cs>, <op>, "-|>", bend: 25deg, klein[wartet im \ Timer `signal`], label-side: left),
    edge(<cs>, <ci>, "-|>", klein[`request_.target`], label-side: left, label-pos: 0.3),
    edge(<cs>, <se>, "-|>", bend: -12deg, klein[`session_`], label-side: right),
    edge(<se>, <cs>, "--|>", bend: -12deg, klein[`pending_call*`], label-side: right),
    edge(<st>, <ss>, "-|>", klein[`state_`], label-side: left),
    edge(<se>, <ss>, "-|>", bend: -12deg, klein[`owner`], label-side: right),
    edge(<ss>, <se>, "--|>", bend: -12deg, klein[`session_`], label-side: right),
    edge(<run>, <se>, "-|>", klein[`self`], label-side: right),
  ),
  kind: image,
  caption: [Ein Client mit einem laufenden Aufruf (links) und einem offenen Stream (rechts). Die Sitzung verweist auf den `pending_call` im Zustand des Aufrufs nur per Adresse; einen Stream hält sie, solange er angemeldet ist. Während der Aufruf wartet, liegt seine Operation in der Warteoperation auf den Timer des `pending_call`.],
) <abb-objekte>

#figure(
  diagram(
    spacing: (9mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`server`* \ #klein[Griff des Nutzers]], name: <sv>, fill: hell(farbe.nutzer), width: 30mm),
    node((0, 1.4), align(center)[*`server_impl`* \ #klein[Acceptor, Strand, \ `sessions_`]], name: <si>, fill: hell(farbe.server), width: 30mm),
    node((0, 2.8), align(center)[*`accept`* \ #klein[Coroutine]], name: <acc>, fill: hell(farbe.server), stroke: (paint: farbe.server, dash: "dashed"), width: 30mm),
    node((1.5, 0), align(center)[*`handler_table`* \ #klein[geteilt, unveränderlich]], name: <ht>, fill: hell(farbe.server), width: 32mm),
    node((1.5, 1.4), align(center)[*`session`* \ #klein[eigener Strand]], name: <se>, fill: hell(farbe.sitzung), width: 32mm),
    node((1.5, 2.8), align(center)[*`connection`* \ #klein[Schreib-Queue]], name: <co>, fill: hell(farbe.transport), width: 32mm),
    node((3, 0), align(center)[*`session::run`* \ #klein[Coroutine. Ihr Completion \ Handler hält `server_impl` \ und `session`]], name: <run>, fill: hell(farbe.sitzung), stroke: (paint: farbe.sitzung, dash: "dashed"), width: 38mm),
    node((3, 1.4), align(center)[*`serve_request`* \ #klein[Coroutine; ruft \ den Handler auf]], name: <sr>, fill: hell(farbe.sitzung), stroke: (paint: farbe.sitzung, dash: "dashed"), width: 38mm),
    node((3, 2.8), align(center)[*`incoming_call`* \ #klein[Handle der Anfrage, \ `context`, `cancellation_signal`]], name: <ic>, fill: hell(farbe.sitzung), width: 38mm),
    node((2.25, 4.1), align(center)[#text(size: 0.84em, weight: "bold")[Platz] \ #klein[`shared_ptr<void>`; der Deleter \ gibt ihn in der Sitzung frei]], name: <pl>, fill: hell(farbe.sitzung), width: 40mm),
    node((4.4, 0.7), align(center)[*`peer`* \ #klein[im Handler \ oder aufgehoben]], name: <pe>, fill: hell(farbe.nutzer), width: 24mm),
    edge(<sv>, <si>, "-|>", klein[`impl_`], label-side: right),
    edge(<acc>, <si>, "-|>", klein[`self`], label-side: right),
    edge(<si>, <ht>, "-|>", klein[`shared_handlers_`], label-side: left),
    edge(<se>, <ht>, "-|>", klein[`handlers_`], label-side: right),
    edge(<si>, <se>, "--|>", klein[`sessions_`], label-side: left),
    edge(<se>, <co>, "-|>", klein[`conn_`], label-side: right),
    edge(<run>, <se>, "-|>", klein[`self`], label-side: right),
    edge(<sr>, <se>, "-|>", klein[`self`], label-side: right),
    edge(<sr>, <ic>, "-|>", klein[`call`], label-side: left),
    edge(<se>, <ic>, "--|>", bend: 14deg, klein[`incoming_`], label-side: right),
    edge(<ic>, <se>, "--|>", bend: 14deg, klein[`owner`], label-side: right),
    edge(<ic>, <pl>, "-|>", klein[`place`], label-side: left),
    edge(<co>, <pl>, "-|>", klein[`keep_alive` \ der Antwort], label-side: left),
    edge(<pe>, <se>, "--|>", klein[`weak_ptr`], label-side: right, label-pos: 0.25),
  ),
  kind: image,
  caption: [Ein Server mit einer Verbindung, auf der ein Aufruf bearbeitet wird. Die Sitzung gehört niemandem außer ihren Coroutinen; der Server hält sie nur schwach.],
) <abb-objekte-server>

Vier Dinge fallen auf:

- *Der Nutzer hält nur Griffe.* `client` und `server` enthalten nichts außer einem `shared_ptr` auf ihre Implementierung, `stream<T>` einen auf seinen Zustand, `peer` nur einen `weak_ptr` auf eine Sitzung. Die eigentlichen Objekte leben so lange, wie irgendjemand sie braucht, auch wenn der Nutzer seinen Griff längst zerstört hat (@kap-lebensdauer).
- *Coroutinen und Operationen besitzen.* Jede Coroutine nimmt die Objekte, die sie braucht, als `shared_ptr` per Wert; die Leseschleife einer Sitzung hält ihre Sitzung, und ihr Completion Handler hält zusätzlich `client_impl` oder `server_impl`, bis die Verbindung zu Ende ist. Ein Aufruf hält über sein Ziel den Client und, solange ein Versuch wartet, die Sitzung. Während er wartet, liegt die Operation selbst, mit ihrem Completion Handler, in der Warteoperation auf den Timer `signal` ihres `pending_call`; bricht die Sitzung den Timer ab, kommt sie wieder frei.
- *Rückverweise sind schwach oder roh.* Die Sitzung verweist auf `pending_call` und `incoming_call` mit rohen Zeigern, und beide Seiten sorgen dafür, dass der Zeiger nie hängt: `call_state` liegt fest im Speicher und trägt seinen `pending_call` aus, bevor er stirbt, notfalls in seinem Destruktor; `serve_request` trägt seinen `incoming_call` aus, bevor er endet. `stream_state`, `incoming_call`, `peer` und der Deleter des Platzes verweisen mit `weak_ptr` auf die Sitzung. So entsteht kein Kreis aus `shared_ptr`, der die Sitzung über ihr Ende hinaus hielte.
- *Der Server besitzt seine Sitzungen nicht.* `sessions_` enthält `weak_ptr`. Eine Sitzung lebt, solange ihre Coroutinen laufen; die Tabelle dient nur dazu, sie bei `stop()` und `async_stop()` zu finden.

Ein Kreis drohte beim Stream, und der Code vermeidet ihn ausdrücklich: Solange ein Stream angemeldet ist, hält die Sitzung seinen `stream_state`, damit er Elemente aufnehmen kann, auch wenn gerade niemand liest; der Client hält die Sitzung. Hielte der `stream_state` über sein Ziel auch den Client, hielten sich alle drei gegenseitig. Deshalb nimmt `stream_state::begin` das Ziel aus der Anfrage, sobald es die Sitzung kennt (#ort("src/stream.cpp", "const std::shared_ptr<session> s = session_of(std::exchange(request_.target, {}));")). Ein Stream überlebt seinen Client also, ohne ihn am Leben zu halten: Wird der Client zerstört, endet die Verbindung, und der Stream liefert noch die Elemente, die schon angekommen sind, danach `operation_aborted` (Test „streams outlive their client“, @kap-streams-leser).

== Griff und Implementierung <kap-architektur-pimpl>

`client` und `server` folgen demselben Muster, einer Variante von Pimpl („pointer to implementation“):

#auszug("include/remote/client.h", "class client {", zeilen: 13, markiert: ("client(const client &) = delete", "client(client &&) = delete"))

Die öffentliche Klasse ist weder kopierbar noch verschiebbar, hält als einziges Datenelement `std::shared_ptr<detail::client_impl> impl_` und leitet jeden Aufruf dorthin weiter. Die Implementierung erbt von `std::enable_shared_from_this`, damit sie in Callbacks und Coroutinen einen `shared_ptr` auf sich selbst weitergeben kann.

Verborgen ist allerdings nur die Implementierung des Servers. `server.h` deklariert `server_impl` bloß vor; die Templates von `server` reichen an private Funktionen ohne Template weiter, die in `server.cpp` stehen: `add_handler`, `serve_stream`, `stop_gracefully`. `client_impl` dagegen steht vollständig in `client.h` (#ort("include/remote/client.h", "class client_impl : public std::enable_shared_from_this<client_impl> {")), denn die Templates von `client` greifen direkt darauf zu: `async_connect` startet `client_impl::connect` auf dessen Strand, `async_call` und `open` übergeben `impl_` als Ziel und `impl_->strand()` als Strand. Was `client_impl` braucht, die Sitzung etwa, kennt `client.h` trotzdem nur als Vorwärtsdeklaration.

#entscheidung(
  [Griff mit `shared_ptr` auf die Implementierung],
  lage: [Coroutinen, Operationen und Callbacks laufen weiter, nachdem der Nutzer `client` oder `server` zerstört hat. Sie greifen auf Strand, Handler-Tabelle und Sitzungen zu.],
  optionen: [(a) Der Destruktor wartet, bis alles fertig ist. Das blockiert und ist unmöglich, wenn er auf dem Thread läuft, der den `io_context` betreibt. (b) Der Nutzer muss das Objekt lange genug leben lassen. Das ist fehleranfällig. (c) Die Implementierung wird geteilt besessen; der Destruktor bittet nur um Schließen.],
  wahl: [(c). Der Destruktor ruft `close()` oder `stop()` auf, beides kehrt sofort zurück. Laufende Coroutinen und Operationen halten `client_impl` oder `server_impl` am Leben, bis sie enden.],
  beleg: [#ort("src/client.cpp", "client::~client()"), #ort("src/server.cpp", "server::~server()"). Tests: „closing the client fails pending calls“, „stopping the server fails pending calls“, „streams outlive their client“.],
)

Warum weder kopierbar noch verschiebbar? Kopieren hätte keine klare Bedeutung: zwei Griffe auf dieselbe Verbindung oder zwei Verbindungen? Verschieben wäre möglich, hinterließe aber einen Griff mit `impl_ == nullptr`, und jede Methode, auch der Destruktor, müsste das prüfen. Wer einen Client herumreichen will, legt ihn selbst in einen `std::unique_ptr` oder `std::shared_ptr`.

Die übrigen Griffe entscheiden anders, und jedes Mal passt die Wahl zu dem, was der Griff bedeutet:

- *`peer` ist kopierbar.* Er ist nur ein Verweis auf eine Verbindung, kein Besitz, und zwei Kopien meinen offensichtlich dieselbe Verbindung; `operator==` vergleicht deshalb die Sitzung, auf die sie zeigen (Test „peers of one connection compare equal“).
- *`stream<T>` ist verschiebbar, aber nicht kopierbar.* Ein Stream hat genau einen Leser; ein verschobener Stream ist leer, und `async_next` auf einem leeren Stream wirft `std::logic_error`. Hier lohnt sich der leere Zustand, weil man Streams in Container legen und aus Funktionen zurückgeben will.
- *`context` ist weder kopierbar noch verschiebbar.* Er gehört zu einem Aufruf und lebt in dessen `incoming_call`; der Handler bekommt ihn als Referenz.

=== Statische Coroutinen mit `self`

Alle Coroutinen von `client_impl`, `server_impl` und `session` sind statische Methoden. Die ihr Objekt brauchen, nehmen es als ersten Parameter `std::shared_ptr<...> self` per Wert. Die Leseschleife der Sitzung ist ein Beispiel:

#auszug("include/remote/detail/session.h", "static boost::asio::awaitable<boost::system::error_code> run(", davor: 3, zeilen: 1)

Eine nicht statische Methode als Coroutine hätte nur den Zeiger `this` in ihrem Frame, ohne Besitz. Ob das Objekt noch lebt, wenn die Coroutine fortsetzt, wäre nicht gesichert. Der Parameter `self` per Wert macht den Besitz sichtbar und erzwingt ihn (@kap-lebensdauer-coroutinen). Nach demselben Muster gebaut sind `client_impl::connect` und `reconnect`, `server_impl::accept` und `stop_gracefully` sowie `session::serve_request`, `serve_notification`, `watch_drain` und `await_credit`. Auch `server::stop_gracefully()` hält sich daran, indem es selbst keine Coroutine ist: Es übergibt nur `impl_` an `server_impl::stop_gracefully`, sodass die Coroutine, die `async_stop` startet, nicht vom Griff abhängt, den der Nutzer zerstören darf. `await_credit` nimmt den Aufruf als rohen Zeiger `incoming_call *`, weil ihn der Frame von `serve_request` besitzt, der auf `await_credit` wartet.

== Executoren und Strands

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Was][Läuft auf],
    [`client_impl`], [Einem eigenen Strand `strand_`, angelegt im Konstruktor. Darauf laufen Verbinden und Wiederverbinden, die Sitzung des Clients mit ihrer Leseschleife, die Handler, die der Client bedient, und alle Schritte seiner Aufrufe und Streams zwischen Start und Abschluss.],
    [`server_impl`], [Einem eigenen Strand für den Acceptor und die Coroutinen von `async_stop`.],
    [Sitzung auf dem Server], [Je Verbindung einem neuen Strand, angelegt bei der Annahme oder in `serve`. Leseschleife, `serve_request` und die Handler dieser Verbindung laufen darauf.],
    [Start eines Aufrufs, eines `async_next`], [Der erste Schritt läuft in `async_call` oder `async_next` selbst, auf dem Thread des Aufrufers, nicht auf dem Executor des Completion Handlers. Bei `co_await` fällt beides zusammen, denn der Thread der Coroutine betreibt ihren Executor, und der ist auch der ihres Handlers; bei einem Callback oder `use_future` kann der Aufrufer jeder Thread sein. Mit `dispatch` geht es dann auf den Strand der Verbindung, sofort, wenn der Aufrufer schon dort läuft.],
    [Dazwischen], [Auf dem Strand der Verbindung: senden, auf Antwort oder Element warten, erneut senden. Abbrüche kommen auf dem Executor des Handlers an und werden an den Strand weitergereicht.],
    [Abschluss eines Aufrufs, eines `async_next`], [Auf dem Executor, der dem Completion Handler zugeordnet ist, ohne eigenen auf dem Strand der Verbindung. Bei `co_await` ist das der Executor der Coroutine.],
    [Synchroner Handler, mit Executor registriert], [Auf diesem Executor, etwa einem Thread-Pool. Die Argumente wandelt der Strand um, und er sendet auch die Antwort (@kap-server-executor).],
    [Generator eines Streams], [Auf dem Strand der Verbindung; ist der Handler mit einem Executor registriert, jeder Schritt auf diesem. Gepackt und gesendet werden die Elemente in jedem Fall auf dem Strand.],
    [Angeschlossener Strom], [Ein Strom aus `attach` oder `serve` darf auf einem anderen Executor laufen; die Sitzung arbeitet trotzdem auf ihrem Strand (@kap-verbindung-strom).],
    [`kv_store` im Beispiel], [Einem eigenen Strand für die Daten, getrennt von allen Verbindungen.],
  ),
  caption: [Wer auf welchem Executor läuft.],
) <tab-architektur-executoren>

Den Executor wählt der Nutzer: `client` und `server` nehmen im Konstruktor einen beliebigen Executor, meist den eines `io_context`, und legen ihre Strands darauf an. `remote` legt selbst keine Threads an. Ob alles auf einem Thread läuft oder auf vielen, entscheidet allein, wie viele Threads `run()` aufrufen. Alle Sitzungen eines Clients teilen sich seinen Strand; alle Sitzungen eines Servers haben je einen eigenen, sodass Verbindungen parallel bedient werden, die Aufrufe einer Verbindung aber nie gleichzeitig. @kap-nebenlaeufigkeit beschreibt, was daraus folgt.

== Abhängigkeiten der Header

#figure(
  diagram(
    spacing: (14mm, 10mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*Nutzercode*], name: <user>, fill: hell(farbe.nutzer), width: 72mm),
    node((0, 1), align(center)[*Öffentliche Header* \ #klein[`remote.h`, `client.h`, `server.h`, `peer.h`, `stream.h`, \ `context.h`, `generator.h`, `introspection.h`, `pipe.h`, \ `procedure.h`, `options.h`, `error.h`, `transport.h`]], name: <pub>, fill: hell(farbe.api), width: 72mm),
    node((0, 2), align(center)[*`detail/`, von Templates gebraucht* \ #klein[`call.h`, `stream_state.h`, `strand_op.h`, `retry.h`, `result.h`, \ `handler.h`, `unique_function.h`, `protocol.h`, \ `any_stream.h`, `buffers.h`]], name: <tpl>, fill: hell(farbe.client), width: 72mm),
    node((1, 1), align(center)[*Quelldateien* \ #klein[`src/*.cpp`]], name: <src>, fill: hell(farbe.transport), width: 34mm),
    node((1, 2), align(center)[*`detail/`, nicht öffentlich eingebunden* \ #klein[`session.h`, `connection.h`]], name: <only>, fill: hell(farbe.sitzung), width: 34mm),
    edge(<user>, <pub>, "-|>"),
    edge(<pub>, <tpl>, "-|>", klein[Templates], label-side: left),
    edge(<src>, <pub>, "-|>"),
    edge(<src>, <only>, "-|>"),
    edge(<only>, <tpl>, "-|>"),
  ),
  kind: image,
  caption: [Wer wen einbindet, in Gruppen (ohne Boost und msgpack). Kein Weg führt vom Nutzercode zu `session.h` oder `connection.h`.],
) <abb-header>

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Header][bindet ein (aus `remote`)],
    [`remote.h`], [alle zwölf übrigen öffentlichen Header],
    [`client.h`], [`error.h`, `options.h`, `procedure.h`, `stream.h`, `transport.h`, `detail/any_stream.h`, `detail/call.h`, `detail/handler.h`, `detail/protocol.h`],
    [`server.h`], [`options.h`, `procedure.h`, `transport.h`, `detail/any_stream.h`, `detail/handler.h`],
    [`peer.h`], [`procedure.h`, `stream.h`, `detail/call.h`, `detail/protocol.h`],
    [`stream.h`], [`procedure.h`, `detail/stream_state.h`],
    [`introspection.h`], [`procedure.h`],
    [`pipe.h`], [`detail/buffers.h`],
    [`detail/call.h`], [`protocol.h`, `result.h`, `retry.h`, `strand_op.h`],
    [`detail/stream_state.h`], [`call.h`, `result.h`, `strand_op.h`],
    [`detail/handler.h`], [`unique_function.h`, `../context.h`, `../generator.h`, `../procedure.h`],
    [`detail/any_stream.h`], [`buffers.h`, `../transport.h`],
    [`detail/protocol.h`, `detail/result.h`], [`../error.h`],
    [`detail/retry.h`], [`../options.h`],
    [`detail/connection.h`], [`any_stream.h`, `protocol.h`, `../options.h`],
    [`detail/session.h`], [`any_stream.h`, `call.h`, `connection.h`, `handler.h`, `protocol.h`, `../context.h`, `../options.h`],
  ),
  caption: [Die direkten Abhängigkeiten. `context.h`, `error.h`, `generator.h`, `options.h`, `procedure.h`, `transport.h`, `detail/strand_op.h`, `detail/unique_function.h` und `detail/buffers.h` binden keinen Header von `remote` ein.],
) <tab-architektur-header>

`client.h` braucht vier Header aus `detail/`, weil seine Templates sie brauchen: `async_call` setzt mit `call.h` die Operation zusammen, `add_procedure` verpackt den Handler mit `handler.h`, `notify` packt mit `protocol.h` den Kopf der Benachrichtigung, und `attach` hüllt den Strom mit `any_stream.h` ein. `session.h` und `connection.h` dagegen bindet kein öffentlicher Header ein. `session.h` binden die Quelldateien `call.cpp`, `client.cpp`, `context.cpp`, `peer.cpp`, `server.cpp`, `session.cpp` und `stream.cpp` ein, `connection.h` nur `session.h` und `connection.cpp`; dazu kommen die Tests in `test_client_server.cpp` und `test_transport.cpp` und das Harness `fuzz_receive.cpp`. Die öffentlichen Header kennen `session` lediglich als Vorwärtsdeklaration, denn sie halten nur Zeiger darauf. Ein Nutzer bindet also nie den Code der Sitzung oder der Verbindung ein, und Änderungen daran erzwingen kein Neuübersetzen seines Codes.

== Wo der Code entsteht: Templates und Quelldateien

Ein großer Teil von `remote` muss in Headern stehen, weil er von den Typen des Nutzers abhängt: `procedure::operator()` packt Argumente beliebiger Typen, `async_call` kennt den Ergebnistyp, `add_procedure` den Typ des Handlers, `stream<T>` den Typ der Elemente, `attach` den Typ des Stroms. Damit dieser Teil klein bleibt, wechselt der Code so früh wie möglich in eine typfreie Darstellung:

- *Beim Aufrufer* hängt nur das Packen der Argumente und das Umwandeln des Ergebnisses vom Typ ab. `call_op<Result>` ist ein dünnes Template: Es legt den Zustand an, gibt ihn weiter und wandelt am Ende mit `convert_result<Result>` um. Alles dazwischen, `call_state`, die Sitzung und die Verbindung, arbeitet mit Bytes und `msgpack::object` und steht in `call.cpp`, `session.cpp` und `connection.cpp`.
- *Beim Handler* verpackt `add_procedure` jeden Handler mit `make_handler` in einen `procedure_handler`: eine `unique_function` mit der festen Signatur `awaitable<msgpack::sbuffer>(context &, const msgpack::object &)`. Danach weiß niemand mehr, welcher Typ dahintersteht; Annehmen, Lesen, Suchen des Handlers und Senden stehen typfrei in `server.cpp` und `session.cpp` (@kap-server-typloeschung).
- *Bei Streams* wandelt `next_op<T>` jedes gelesene Element mit `convert_value<T>` um, und auf der schreibenden Seite serialisiert ein Template jedes Element, das der Generator liefert. Kredit, Puffer und Abbruch stehen typfrei in `stream.cpp` und `session.cpp` (@kap-streams).
- *Beim Transport* hält `any_stream` einen TCP-Socket direkt und jeden anderen Strom hinter einer Typlöschung, die ein Template beim Anschließen erzeugt. Die Verbindung selbst kennt nur `any_stream` (@kap-verbindung-strom).

#merke[Typen gibt es nur an den Rändern: beim Binden der Argumente, beim Registrieren des Handlers, beim Umwandeln von Ergebnis und Elementen und beim Anschließen eines Stroms. Dazwischen fließen nur Bytes und msgpack-Objekte. Deshalb kann der meiste Code in `.cpp`-Dateien stehen, und deshalb kennen Sitzung und Verbindung keinen einzigen Typ des Nutzers.]

#fragen(
  [Welche Schichten hat `remote`, und an welchen Stellen ist die Schichtung nicht streng?],
  [Warum ist die Sitzung eine eigene Schicht, und was unterscheidet Client und Server dann noch?],
  [Wer hält eine Sitzung am Leben, und warum hält der Server seine Sitzungen nur als `weak_ptr`?],
  [Was passiert mit `client_impl`, wenn der Nutzer den `client` zerstört, während ein Aufruf läuft?],
  [Warum darf die Sitzung mit rohen Zeigern auf `pending_call` und `incoming_call` verweisen?],
  [Warum ist `client` weder kopierbar noch verschiebbar, `peer` aber kopierbar und `stream<T>` verschiebbar?],
  [Wo läuft ein Aufruf an, wo wartet er, und auf welchem Executor endet er?],
  [Welche Teile von `remote` müssen in Headern stehen, und warum bindet kein öffentlicher Header `session.h` oder `connection.h` ein?],
)
