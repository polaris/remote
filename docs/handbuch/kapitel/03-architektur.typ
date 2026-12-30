#import "../../vorlage.typ": *

= Architektur <kap-architektur>

Dieses Kapitel zeigt, wie `remote` gegliedert ist: welche Schichten es gibt, welche Objekte zur Laufzeit existieren, wem was gehört und wie die Header voneinander abhängen. Die Abläufe in den Schichten beschreiben die folgenden Kapitel.

== Vier Schichten <kap-architektur-schichten>

#figure(
  block(width: 100%)[
    #set text(size: 8.5pt)
    #let kasten(body, fill: white, stroke: 0.6pt + luma(120)) = block(width: 100%, height: 100%,
      fill: fill, stroke: stroke, inset: 4pt, radius: 2pt, align(center + horizon, body))
    #grid(
      columns: (1fr,) * 4,
      rows: (5mm, 11mm, 5mm, 13mm, 5mm, 13mm, 5mm, 12mm, 5mm, 9mm),
      gutter: 3pt,
      grid.cell(colspan: 4, align(left, text(weight: "bold")[Nutzercode])),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.nutzer))[gemeinsamer Header mit `procedure`-Objekten]),
      kasten(fill: hell(farbe.nutzer))[Aufrufer], kasten(fill: hell(farbe.nutzer))[Handler],
      grid.cell(colspan: 4, align(left, text(weight: "bold")[Typisierte API (`procedure.h`)])),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.api))[`procedure<R(Args...)>` \ #klein[Name und Signatur, bindet Argumente]]),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.api))[`invocation<R>` \ #klein[Name, serialisierte Argumente, Zeitgrenze]]),
      grid.cell(colspan: 4, align(left, text(weight: "bold")[Endpunkte (`client.h`, `server.h`)])),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.client))[`client` → `client_impl` \ #klein[Strand, wartende Aufrufe, msgid-Zähler]]),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.server))[`server` → `server_impl` \ #klein[Acceptor, Handler-Tabelle, Verbindungen]]),
      grid.cell(colspan: 4, align(left, text(weight: "bold")[Transport und Protokoll (`detail/`)])),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.transport))[`connection` \ #klein[Nachrichten lesen, Grenzen, Schreib-Queue]]),
      grid.cell(colspan: 2, kasten(fill: hell(farbe.protokoll))[`protocol` \ #klein[msgpack-rpc packen und zerlegen]]),
      grid.cell(colspan: 4, align(left, text(weight: "bold")[Grundlage])),
      grid.cell(colspan: 2, kasten[Boost.Asio: Sockets, Strands, Coroutinen, Timer]),
      kasten[msgpack-cxx], kasten[`error.h`: Fehlercodes],
    )
  ],
  kind: image,
  caption: [Die Schichten. Jede kennt nur die Schichten darunter. Client und Server teilen sich Transport und Protokoll.],
) <abb-schichten>

- *Typisierte API.* `procedure` und `invocation` sind reine Werttypen ohne Ein- und Ausgabe. Sie tragen die Signatur einer Prozedur im Typ und serialisieren Argumente. Sie hängen nur von msgpack ab.
- *Endpunkte.* `client` und `server` sind die beiden Klassen, mit denen ein Nutzer arbeitet. Hier liegt die eigentliche Logik: Zuordnung von Antworten zu Aufrufen, Zeitgrenzen, Annahme von Verbindungen, Aufruf der Handler.
- *Transport und Protokoll.* `connection` macht aus einem TCP-Socket einen Strom von msgpack-Nachrichten. `protocol` macht aus msgpack-Objekten Anfragen, Antworten und Benachrichtigungen und umgekehrt. Beide wissen nichts von Clients, Servern oder Typen.
- *Grundlage.* Asio für Ein- und Ausgabe und Nebenläufigkeit, msgpack-cxx für das Format, `error.h` für die Fehlercodes, die alle Schichten nutzen.

Die Trennung zwischen Transport und Protokoll hat einen praktischen Grund: `protocol` lässt sich ohne Netz testen. `test_protocol.cpp` packt und zerlegt Nachrichten nur im Speicher (@kap-werkzeuge-tests).

== Komponenten und Dateien

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Komponente][Aufgabe][Dateien],
    [`procedure`, `invocation`], [Signatur im Typ, Argumente sofort serialisieren.], [`procedure.h`],
    [`client`, `client_impl`], [Verbinden, Aufrufe senden, Antworten zuordnen, Zeitgrenzen, Abbruch.], [`client.h`, `client.cpp`],
    [`server`, `server_impl`], [Handler registrieren, Verbindungen annehmen, Anfragen ausführen.], [`server.h`, `server.cpp`],
    [Typlöschung], [Handler beliebigen Typs in eine einheitliche Funktion verpacken.], [`server.h` (`detail::invoke`)],
    [`connection`], [Nachrichten aus dem TCP-Strom lösen, Grenzen prüfen, Schreib-Queue.], [`detail/connection.h`, `connection.cpp`],
    [`protocol`], [Nachrichten packen und zerlegen, Fehlerobjekte deuten.], [`detail/protocol.h`, `protocol.cpp`],
    [`options`], [Grenzen und Zeitgrenze, für Client und Server.], [`options.h`],
    [`error`], [Fehlercodes und ihre `error_category`.], [`error.h`, `error.cpp`],
  ),
  caption: [Komponenten.],
)

== Das Objektmodell zur Laufzeit <kap-architektur-objekte>

@abb-objekte zeigt die Objekte eines verbundenen Clients und eines Servers mit einer Verbindung, und wer wen am Leben hält. Durchgezogene Pfeile sind `std::shared_ptr` (besitzend), gestrichelte `std::weak_ptr` oder rohe Zeiger (nicht besitzend).

#figure(
  diagram(
    spacing: (6mm, 8mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`client`* \ #klein[vom Nutzer]], name: <cl>, fill: hell(farbe.nutzer), width: 30mm),
    node((0, 1), align(center)[*`client_impl`* \ #klein[Strand, `pending_calls_`]], name: <ci>, fill: hell(farbe.client), width: 30mm),
    node((1.2, 0.2), align(center)[Coroutine `call` \ #klein[Frame mit `pending_call`]], name: <co-call>, fill: hell(farbe.client), stroke: (paint: farbe.client, dash: "dashed"), width: 32mm),
    node((1.2, 1.8), align(center)[Coroutine \ `receive_responses`], name: <co-recv>, fill: hell(farbe.client), stroke: (paint: farbe.client, dash: "dashed"), width: 32mm),
    node((0, 2.6), align(center)[*`connection`* \ #klein[Socket, Unpacker, Queue]], name: <cc>, fill: hell(farbe.transport), width: 30mm),
    node((3.2, 2.6), align(center)[*`connection`* \ #klein[eigener Strand]], name: <sc>, fill: hell(farbe.transport), width: 30mm),
    node((3.2, 1), align(center)[*`server_impl`* \ #klein[Acceptor, `handlers_`, \ `connections_`]], name: <si>, fill: hell(farbe.server), width: 30mm),
    node((3.2, 0), align(center)[*`server`* \ #klein[vom Nutzer]], name: <sv>, fill: hell(farbe.nutzer), width: 30mm),
    node((4.6, 1.8), align(center)[Coroutine `serve` \ #klein[eine je Verbindung]], name: <co-serve>, fill: hell(farbe.server), stroke: (paint: farbe.server, dash: "dashed"), width: 30mm),
    node((4.6, 3.4), align(center)[Coroutine \ `handle_request` \ #klein[eine je Anfrage]], name: <co-req>, fill: hell(farbe.server), stroke: (paint: farbe.server, dash: "dashed"), width: 30mm),
    node((4.6, 0.2), align(center)[Handler \ #klein[`shared_ptr<Handler>` \ in `std::function`]], name: <h>, fill: hell(farbe.nutzer), width: 30mm),
    edge(<cl>, <ci>, "-|>", klein[`impl_`], label-side: right),
    edge(<ci>, <cc>, "-|>", klein[`connection_`], label-side: left),
    edge(<co-call>, <ci>, "-|>", shift: 4pt, klein[`self`], label-side: left),
    edge(<ci>, <co-call>, "--|>", shift: 4pt, klein[`pending_call*`], label-side: left, label-pos: 0.72),
    edge(<co-recv>, <ci>, "-|>", klein[`self`], label-side: right),
    edge(<co-recv>, <cc>, "-|>", klein[`conn`]),
    edge(<cc>, <sc>, "<|-|>", stroke: 1.2pt + farbe.transport, klein[TCP]),
    edge(<sv>, <si>, "-|>", klein[`impl_`], label-side: right),
    edge(<si>, <sc>, "--|>", klein[`weak_ptr`], label-side: right),
    edge(<si>, <h>, "-|>", klein[`handlers_`], label-side: left),
    edge(<co-serve>, <si>, "-|>", klein[`self`], label-side: right),
    edge(<co-serve>, <sc>, "-|>", klein[`conn`]),
    edge(<co-req>, <sc>, "-|>", klein[`conn`], label-side: left),
  ),
  caption: [Objekte und Besitz. Gestrichelte Kästen sind Coroutinen; ihre Frames halten `shared_ptr` auf die Objekte, die sie brauchen.],
) <abb-objekte>

Drei Dinge fallen auf:

- *Der Nutzer hält nur Griffe.* `client` und `server` enthalten nichts außer einem `shared_ptr` auf ihre Implementierung. Die eigentlichen Objekte leben so lange, wie irgendjemand sie braucht, auch wenn der Nutzer seinen Griff längst zerstört hat. Laufende Coroutinen halten sie am Leben (@kap-lebensdauer).
- *Coroutinen besitzen.* Jede Coroutine nimmt die Objekte, die sie braucht, als `shared_ptr` per Wert. Damit liegen sie in ihrem Frame und können nicht wegfallen, während die Coroutine wartet.
- *Der Server besitzt seine Verbindungen nicht.* `connections_` enthält `weak_ptr`. Eine Verbindung lebt, solange ihre Coroutinen laufen; die Tabelle dient nur dazu, sie bei `stop()` zu finden und zu schließen.

== Griff und Implementierung <kap-architektur-pimpl>

`client` und `server` folgen demselben Muster, einer Variante von Pimpl („pointer to implementation“):

#auszug("include/remote/client.h", "class client {", bis: "    executor_type get_executor() const noexcept;", markiert: ("client(const client &) = delete", "client(client &&) = delete"))

Die öffentliche Klasse ist weder kopierbar noch verschiebbar und leitet jeden Aufruf an `impl_` weiter. Die Implementierung erbt von `std::enable_shared_from_this`, damit sie in Callbacks und Coroutinen einen `shared_ptr` auf sich selbst weitergeben kann.

#entscheidung(
  [Griff mit `shared_ptr` auf die Implementierung],
  lage: [Coroutinen und Callbacks laufen weiter, nachdem der Nutzer `client` oder `server` zerstört hat. Sie greifen auf Strand, Tabellen und Verbindung zu.],
  optionen: [(a) Der Destruktor wartet, bis alles fertig ist. Das blockiert und ist unmöglich, wenn er auf dem Thread läuft, der den `io_context` betreibt. (b) Der Nutzer muss das Objekt lange genug leben lassen. Das ist fehleranfällig. (c) Die Implementierung wird geteilt besessen; der Destruktor bittet nur um Schließen.],
  wahl: [(c). Der Destruktor ruft `close()` oder `stop()` auf, beides kehrt sofort zurück. Laufende Coroutinen halten `client_impl` oder `server_impl` am Leben, bis sie enden.],
  beleg: [#ort("src/client.cpp", "client::~client()"), #ort("src/server.cpp", "server::~server()"). Tests: „closing the client fails pending calls“, „stopping the server fails pending calls“.],
)

Warum weder kopierbar noch verschiebbar? Kopieren hätte keine klare Bedeutung: zwei Griffe auf dieselbe Verbindung oder zwei Verbindungen? Verschieben wäre möglich, hinterließe aber einen Griff mit `impl_ == nullptr`, und jede Methode, auch der Destruktor, müsste das prüfen. Wer einen Client herumreichen will, legt ihn selbst in einen `std::unique_ptr` oder `std::shared_ptr`.

=== Statische Coroutinen mit `self`

Alle Coroutinen in `client_impl` und `server_impl` sind statische Methoden, die die Implementierung als ersten Parameter `std::shared_ptr<...> self` per Wert nehmen:

#auszug("include/remote/client.h", "    static boost::asio::awaitable<void> connect(std::shared_ptr<client_impl> self,", zeilen: 2)

Eine nicht statische Methode als Coroutine hätte nur den Zeiger `this` in ihrem Frame, ohne Besitz. Ob das Objekt noch lebt, wenn die Coroutine fortsetzt, wäre nicht gesichert. Der Parameter `self` per Wert macht den Besitz sichtbar und erzwingt ihn (@kap-lebensdauer-coroutinen).

== Executoren und Strands

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Objekt][Executor],
    [`client_impl`], [Ein Strand `strand_`, angelegt im Konstruktor. Darauf laufen alle Coroutinen des Clients, und darauf liegt sein Socket.],
    [`server_impl`], [Ein Strand für den Acceptor. Die Schleife, die Verbindungen annimmt, läuft darauf.],
    [Verbindung auf dem Server], [Je ein eigener Strand, angelegt bei der Annahme. Leseschleife und alle Anfragen dieser Verbindung laufen darauf.],
    [`kv_store` im Beispiel], [Ein eigener Strand für die Daten, getrennt von allen Verbindungen.],
  ),
  caption: [Wer auf welchem Executor läuft.],
)

Den Executor wählt der Nutzer: `client` und `server` nehmen im Konstruktor einen beliebigen Executor, meist den eines `io_context`. `remote` legt selbst keine Threads an. Ob alles auf einem Thread läuft oder auf vielen, entscheidet allein, wie viele Threads `run()` aufrufen. @kap-nebenlaeufigkeit beschreibt, was daraus folgt.

== Abhängigkeiten der Header

#figure(
  diagram(
    spacing: (8mm, 9mm),
    node-stroke: 0.6pt,
    node-inset: 5pt,
    node-corner-radius: 2pt,
    edge-stroke: 0.7pt,
    node((1.5, 0), [`remote.h`], name: <r>),
    node((0, 1), [`client.h`], name: <c>, fill: hell(farbe.client)),
    node((1, 1), [`server.h`], name: <s>, fill: hell(farbe.server)),
    node((2, 1), [`procedure.h`], name: <p>, fill: hell(farbe.api)),
    node((3, 1), [`options.h`], name: <o>),
    node((0, 2), [`detail/protocol.h`], name: <pr>, fill: hell(farbe.protokoll)),
    node((1.5, 2), [`error.h`], name: <e>, fill: hell(farbe.fehler)),
    node((3, 2), [`detail/connection.h`], name: <cn>, fill: hell(farbe.transport)),
    node((3, 3), klein[nur von `client.cpp`, \ `server.cpp`, `connection.cpp`], stroke: none),
    edge(<r>, <c>, "-|>"), edge(<r>, <s>, "-|>"), edge(<r>, <p>, "-|>"), edge(<r>, <o>, "-|>"),
    edge(<c>, <pr>, "-|>"), edge(<c>, <p>, "-|>", bend: 20deg), edge(<c>, <o>, "-|>", bend: 25deg),
    edge(<s>, <p>, "-|>"), edge(<s>, <o>, "-|>", bend: -20deg),
    edge(<pr>, <e>, "-|>"), edge(<c>, <e>, "-|>"),
    edge(<cn>, <o>, "-|>"),
  ),
  caption: [Welcher Header welchen einbindet (ohne Boost und msgpack).],
) <abb-header>

`client.h` braucht `detail/protocol.h`, weil `async_call` ein Template ist: Es packt die Anfrage mit `pack_request`, und das muss im Header sichtbar sein. `connection` kennen die öffentlichen Header nur als Vorwärtsdeklaration. Ein Nutzer bindet also nie den Header mit dem Socket-Code ein, und Änderungen an der Verbindung erzwingen kein Neuübersetzen des Nutzercodes.

== Wo der Code entsteht: Templates und Quelldateien

Ein großer Teil von `remote` muss in Headern stehen, weil er von den Typen des Nutzers abhängt: `procedure::operator()` packt Argumente beliebiger Typen, `client::async_call` kennt den Ergebnistyp, `server::add_procedure` den Typ des Handlers. Damit dieser Teil klein bleibt, wechselt der Code so früh wie möglich in eine typfreie Darstellung:

- Auf dem Client hängt nur das Packen der Argumente und das Umwandeln des Ergebnisses vom Typ ab. Dazwischen arbeitet `client_impl::transact` mit Bytes und `msgpack::object`, und `transact` steht in `client.cpp`.
- Auf dem Server verpackt `add_procedure` jeden Handler in eine `procedure_handler`, eine `std::function` mit fester Signatur. Alles danach, also Annahme, Lesen, Suchen des Handlers, Senden, steht typfrei in `server.cpp` (@kap-server-typloeschung).

#merke[Typen gibt es nur an den Rändern: beim Binden der Argumente, beim Registrieren des Handlers und beim Umwandeln des Ergebnisses. Dazwischen fließen nur Bytes und msgpack-Objekte. Deshalb kann der meiste Code in `.cpp`-Dateien stehen.]

#fragen(
  [Welche vier Schichten hat `remote`, und was weiß jede von den anderen?],
  [Warum hält der Server seine Verbindungen nur als `weak_ptr`?],
  [Was passiert mit `client_impl`, wenn der Nutzer den `client` zerstört, während ein Aufruf läuft?],
  [Warum ist `client` weder kopierbar noch verschiebbar?],
  [Warum sind die Coroutinen statische Methoden mit einem Parameter `self`?],
  [Welche Teile von `remote` müssen in Headern stehen, und wie hält der Entwurf diese Teile klein?],
)
