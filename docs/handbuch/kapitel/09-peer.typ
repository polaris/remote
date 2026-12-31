#import "../../vorlage.typ": *

= Kontext und Peer: Aufrufe in beide Richtungen <kap-peer>

Bis Version 0.3.0 fragte nur der Client, und der Server antwortete. Seit 0.4.0 sind die beiden Enden einer Verbindung gleichberechtigt: Beide können Prozeduren anbieten, und beide können die andere Seite aufrufen. Ein Handler erfährt aus seinem _Kontext_, welchen Aufruf er bedient, und erreicht über den _Peer_ die Gegenseite, etwa um während eines Aufrufs zurückzufragen oder um später Ereignisse zu melden.

Dieses Kapitel beschreibt Kontext und Peer und was aus Aufrufen in beide Richtungen für Lebensdauer und Verklemmungen folgt. Wie eine Verbindung Nachrichten verteilt, beschreibt @kap-sitzung; wie ein Handler in die Handler-Tabelle kommt, @kap-server-typloeschung.

== Zwei gleichberechtigte Enden <kap-peer-enden>

Ein Client und ein Server unterscheiden sich nur darin, wie ihre Verbindungen entstehen: Der Client baut eine auf, der Server nimmt sie an. Danach bedient auf beiden Seiten dieselbe Klasse die Verbindung, die Sitzung (`session`). Jede Sitzung führt zwei Tabellen: die Aufrufe dieser Seite, die auf ihre Antwort warten, und die Aufrufe der Gegenseite, deren Handler gerade laufen (@kap-sitzung-ausgehend, @kap-sitzung-eingehend). Welche Handler es gibt, steht in der Handler-Tabelle der Seite, die alle ihre Sitzungen teilen.

#figure(
  diagram(
    spacing: (9mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`client`* \ #klein[vom Nutzer]], name: <c>, fill: hell(farbe.nutzer), width: 32mm),
    node((0, 1), align(center)[*`client_impl`* \ #klein[Verbinden, Wiederholen]], name: <ci>, fill: hell(farbe.client), width: 32mm),
    node((0, 2), align(center)[*`session`* \ #klein[eigene Aufrufe, \ Aufrufe der Gegenseite]], name: <cs>, fill: hell(farbe.sitzung), width: 32mm),
    node((0, 3.2), align(center)[Handler-Tabelle \ #klein[eingefroren beim Verbinden]], name: <ct>, fill: hell(farbe.nutzer), width: 32mm),
    node((3, 0), align(center)[*`server`* \ #klein[vom Nutzer]], name: <s>, fill: hell(farbe.nutzer), width: 32mm),
    node((3, 1), align(center)[*`server_impl`* \ #klein[Annehmen, Stoppen]], name: <si>, fill: hell(farbe.server), width: 32mm),
    node((3, 2), align(center)[*`session`* \ #klein[eine je Verbindung]], name: <ss>, fill: hell(farbe.sitzung), width: 32mm),
    node((3, 3.2), align(center)[Handler-Tabelle \ #klein[eingefroren bei `start()`]], name: <st>, fill: hell(farbe.nutzer), width: 32mm),
    edge(<c>, <ci>, "-|>"),
    edge(<ci>, <cs>, "-|>"),
    edge(<cs>, <ct>, "-|>"),
    edge(<s>, <si>, "-|>"),
    edge(<si>, <ss>, "--|>", klein[`weak_ptr`], label-side: left),
    edge(<ss>, <st>, "-|>"),
    edge(<cs>, <ss>, "-|>", bend: 18deg, stroke: 1pt + farbe.client, klein[`client.async_call(…)`]),
    edge(<ss>, <cs>, "-|>", bend: 18deg, stroke: 1pt + farbe.server, klein[`ctx.peer().async_call(…)`]),
  ),
  caption: [Beide Enden einer Verbindung haben eine Sitzung und eine Handler-Tabelle. Der Client ruft über `client` auf, ein Handler auf einer der beiden Seiten über den Peer seines Aufrufs.],
) <abb-symmetrie>

@tab-wer-ruft fasst zusammen, wer auf welchem Weg aufruft und anbietet. Der einzige Unterschied, der bleibt: Nur der Client kann von sich aus eine Verbindung aufbauen und, mit `options::reconnect`, neu aufbauen. Ein Server erreicht einen Client nur über eine Verbindung, die dieser aufgebaut hat, und damit nur über einen Peer.

#figure(
  table(
    columns: (auto, 1fr, 1fr),
    table.header[][Client][Server],
    [Prozeduren anbieten], [`client::add_procedure`, vor dem ersten Verbinden], [`server::add_procedure`, vor `start()`],
    [Die Gegenseite aufrufen], [`client.async_call`, `open`, `notify`; aus einem Handler auch über `ctx.peer()`], [nur aus einem Handler, über `ctx.peer()` oder einen aufbewahrten Peer],
    [Wiederholen und Wiederverbinden], [ja, wenn `options` es erlauben (@kap-client-wiederholen)], [nein: Aufrufe über einen Peer gehen genau einmal hinaus],
    [Unbekannte Prozedur], [Antwort `unknown_procedure`], [Antwort `unknown_procedure`],
  ),
  caption: [Wer wie aufruft und anbietet.],
) <tab-wer-ruft>

Die letzte Zeile war in 0.3.0 anders: Ein Client ignorierte Anfragen, etwa die einer anderen msgpack-rpc-Implementierung, die dann ewig auf eine Antwort wartete. Heute beantwortet seine Sitzung sie wie jede andere mit `unknown_procedure`, wenn er die Prozedur nicht anbietet (Test „clients answer calls to procedures they do not serve with unknown_procedure“).

== Der Kontext eines Aufrufs <kap-peer-kontext>

Ein Handler, der als ersten Parameter, vor den Argumenten der Prozedur, eine `remote::context &` nimmt, bekommt den Kontext des Aufrufs, den er bedient:

#auszug("include/remote/context.h", "    /// The name of the procedure that was called.", bis: "    bool cancelled() const noexcept;", markiert: ("remote::peer peer() const;", "bool cancelled() const noexcept;"))

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Mitglied][Wozu],
    [`method()`], [Der Name der aufgerufenen Prozedur, etwa für ein Protokoll oder für einen Handler, der mehrere Prozeduren bedient.],
    [`is_notification()`], [Ob der Aufrufer eine Antwort erwartet. Ein Handler kann bei einer Benachrichtigung teure Arbeit sparen, deren Ergebnis niemand liest.],
    [`get_executor()`], [Der Strand der Verbindung, auf dem der Handler läuft, sofern er nicht mit einem eigenen Executor registriert wurde (@kap-server-executor). Etwa für einen Timer des Handlers, wie im Beispiel weiter unten.],
    [`peer()`], [Die Gegenseite, um sie aufzurufen (@kap-peer-lebensdauer).],
    [`cancelled()`], [Ob der Aufruf abgebrochen wurde: vom Aufrufer, durch dessen Zeitgrenze oder weil die Verbindung verloren ging.],
  ),
  caption: [Was ein Handler aus dem Kontext erfährt.],
)

Das Beispiel aus der README protokolliert jede Zeile mit dem Namen der Prozedur und unterscheidet Benachrichtigungen von Anfragen:

```cpp
inline constexpr remote::procedure<"log_line", void(std::string)> log_line;

server.add_procedure(log_line, [](remote::context &ctx, const std::string &line) {
    std::clog << ctx.method() << (ctx.is_notification() ? " (notification): " : ": ") << line << '\n';
});
```

=== Mit oder ohne Kontext: entschieden beim Übersetzen

Ob ein Handler den Kontext bekommt, entscheidet der Compiler an seiner Signatur. Das Concept `handler_for` lässt beide Formen zu:

#auszug("include/remote/detail/handler.h", "concept handler_for =", zeilen: 2)

`call_handler` ruft den Handler ohne Kontext auf, wenn das geht, und sonst mit (@kap-server-typloeschung). Ein Handler, der beides annimmt, etwa ein Lambda mit `auto &&...`, bekommt also keinen Kontext. Zur Laufzeit gibt es für die Wahl keinen Zweig: `if constexpr` trifft sie beim Übersetzen. Den Kontext selbst legt die Sitzung für jeden Aufruf an, aber er ist nur ein Zeiger im `incoming_call`.

=== Woher der Kontext kommt und wie lange er lebt

Der Kontext ist kein eigenes Objekt mit eigenen Daten. Er ist ein Mitglied von `incoming_call`, dem Objekt, das die Sitzung für jeden eingehenden Aufruf anlegt (@kap-sitzung-eingehend), und hält nur einen Zeiger darauf. Jede Methode liest den Aufruf:

#auszug("src/context.cpp", "std::string_view context::method() const noexcept {", bis: "    return remote::peer{call_->owner, call_->strand};")

Den `incoming_call` hält die Coroutine, die den Aufruf bedient, als `shared_ptr` in ihrem Frame. Deshalb gilt der Kontext, bis der Handler zurückkehrt oder, wenn er ein Awaitable liefert, bis dieses fertig ist. Ein asynchroner Handler darf ihn sogar als Referenzparameter seiner Coroutine nehmen, was sonst eine Falle ist (@kap-lebensdauer-coroutinen):

#auszug("tests/test_client_server.cpp", "        server.add_procedure(api::delayed_method,", bis: "                             });", davor: 1)

clang-tidy warnt an dieser Stelle trotzdem (`cppcoreguidelines-avoid-reference-coroutine-parameters`), denn es kann nicht wissen, dass `remote` den Kontext so lange am Leben hält. Der Test unterdrückt die Warnung mit einer Begründung im Kommentar.

#vorsicht[Der Kontext gehört zum Aufruf, nicht zur Verbindung. Wer nach dem Aufruf noch etwas mit der Gegenseite vorhat, bewahrt nicht den Kontext auf, sondern den Peer, den `ctx.peer()` liefert: einen kopierbaren Wert. Ein Zeiger auf den Kontext hängt, sobald der Aufruf vorbei ist.]

Alle Methoden des Kontexts dürfen von jedem Thread aus gerufen werden. `method`, `notification`, `strand` und `owner` sind konstante Mitglieder des `incoming_call`, die sich nach dem Anlegen nicht mehr ändern, und `cancelled` ist ein `std::atomic<bool>`. Das ist wichtig für Handler, die auf einem Thread-Pool laufen.

=== Abbruch sehen

`cancelled()` wird wahr, wenn die Sitzung den Aufruf abbricht: weil die Gegenseite `remote.cancel` geschickt hat, nachdem ihr Aufrufer abgebrochen hat oder seine Zeitgrenze abgelaufen ist, oder weil die Verbindung verloren ging und niemand die Antwort mehr empfängt (@kap-sitzung-abbruch). Benachrichtigungen werden nie abgebrochen: Sie haben keine Nachrichten-ID, über die ein `remote.cancel` sie finden könnte.

Was ein Abbruch bewirkt, hängt von der Art des Handlers ab:

- *Ein asynchroner Handler* wird zusätzlich über den Cancellation Slot seiner Coroutine abgebrochen: Die Operation, auf die er gerade wartet, scheitert mit `operation_aborted`, und ebenso die nächste, die er beginnt. `cancelled()` hilft ihm dann, einen Abbruch von anderen Fehlern zu unterscheiden.
- *Ein synchroner Handler* lässt sich nicht unterbrechen. Läuft er lange, etwa auf einem Thread-Pool, kann er `cancelled()` in seiner Schleife abfragen und früh aufhören. Der Cancellation Slot wird ihm bewusst nicht weitergereicht (@kap-server-executor).

Der Test-Handler `wait_for_release` läuft auf einem Thread-Pool und wartet, bis er freigegeben oder abgebrochen wird:

#auszug("tests/test_client_server.cpp", "        server.add_procedure(api::wait_for_release, pool.get_executor()", bis: "            return cancelled;")

#entscheidung(
  [Der Kontext als optionaler erster Parameter],
  lage: [Manche Handler brauchen Auskunft über ihren Aufruf: den Peer für Rückrufe, den Abbruch, den Namen der Prozedur. Die meisten brauchen nichts davon.],
  optionen: [(a) Jeder Handler nimmt einen Kontext. Das bricht bestehenden Code und macht jeden einfachen Handler länger. (b) Eine thread-lokale Variable „aktueller Aufruf“. Sie stimmt nicht mehr, sobald eine Coroutine wartet und ein anderer Aufruf auf demselben Thread läuft, und auf einem Thread-Pool erst recht nicht. (c) Ein optionaler erster Parameter, den der Compiler an der Signatur erkennt.],
  wahl: [(c). Der Kontext reist als Argument und ist an den Aufruf gebunden. Die Wahl kostet zur Laufzeit keinen Zweig, und weil der Kontext nur ein Zeiger auf `incoming_call` ist, entsteht er ohne eigene Speicheranforderung.],
  beleg: [#ort("include/remote/detail/handler.h", "concept handler_for ="), #ort("include/remote/detail/handler.h", "decltype(auto) call_handler("). Tests: „handlers that take a context learn about the call“, „the context stays valid while an asynchronous handler waits“, „the context tells notifications from requests“, „synchronous handlers on a thread pool see that their call was cancelled“.],
)

== Der Peer: ein schwacher Griff auf die Gegenseite <kap-peer-lebensdauer>

`ctx.peer()` liefert die andere Seite der Verbindung als `remote::peer`. Ein Peer hat dieselben Operationen wie ein Client, `async_call`, `open` und `notify`, und besteht aus genau zwei Dingen:

#auszug("include/remote/peer.h", "    friend class context;", bis: "    executor_type strand_;", markiert: ("std::weak_ptr<detail::session> session_;",))

Nur der Kontext kann einen Peer bauen; danach lässt er sich frei kopieren und von jedem Thread aus benutzen, denn alles, was er tut, schickt er auf den Strand.

Ein Aufruf über den Peer läuft durch dieselbe Operation wie ein Aufruf des Clients (@kap-client-op). Nur sein Ziel ist ein anderes: statt des `client_impl` der `weak_ptr` auf die Sitzung. `call_target` ist ein `std::variant` aus beiden.

#auszug("include/remote/peer.h", "auto peer::async_call(invocation<Result> call, Token &&token) const {", markiert: ("    return detail::async_call<Result>({.target = session_,", ".idempotent = false},"))

Auf dem Strand fragt der Aufruf zuerst, ob es die Sitzung noch gibt: `session_of` sperrt den `weak_ptr`. Ist die Sitzung fort, scheitert der Aufruf mit `not_connected`, bevor irgendetwas gesendet wird. Lebt sie, hält der Aufruf sie, solange er auf seine Antwort wartet, und lässt sie danach los.

Eine Benachrichtigung über den Peer braucht keinen Zustand. `send_notification` schickt sie auf den Strand und sperrt dort den `weak_ptr`; ist die Sitzung fort, verfällt die Benachrichtigung ohne Fehler:

#auszug("src/peer.cpp", "void peer::send_notification(detail::outgoing_message notification) const {")

Läuft der Aufrufer schon auf dem Strand, etwa in einem Handler derselben Verbindung, führt `boost::asio::dispatch` das Lambda sofort aus, und ebenso beginnt dann ein Aufruf sofort (@kap-client-strandop). Deshalb geht ein Aufruf, den ein Handler macht, vor allem hinaus, was er danach sendet (Test „a call that a handler makes goes out before what the handler sends after it“).

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Operation][Verhalten über einen Peer],
    [`async_call`], [Wie beim Client, aber genau ein Versuch, auch wenn `max_attempts` mehr erlaubt und die Prozedur idempotent ist. Zeitgrenze: die der Invocation oder `call_timeout` der Seite, die aufruft. Ist die Verbindung zu: `not_connected`.],
    [`open`], [Öffnet einen Stream auf der Gegenseite (@kap-streams-leser), ebenfalls ohne Wiederholung.],
    [`notify`], [Verfällt ohne Fehler, wenn die Verbindung zu ist.],
    [`get_executor()`], [Der Strand der Verbindung.],
    [`==`], [Wahr, wenn beide Peers dieselbe Verbindung meinen, auch nachdem sie geschlossen ist.],
  ),
  caption: [Die Operationen eines Peers.],
)

Warum kein zweiter Versuch? Ein Peer gehört zu genau einer Sitzung, und eine Sitzung kommt nicht wieder, wenn ihre Verbindung scheitert. Verbindet sich der Client neu, entsteht eine neue Sitzung mit neuen Peers; der alte Peer bleibt tot. Ein Aufruf über ihn hätte nichts, wohin er erneut gesendet werden könnte. `call_state::retry` bricht deshalb ab, wenn das Ziel kein Client ist (@kap-client-wiederholen).

Der Vergleich zweier Peers vergleicht nicht die Zeiger auf die Sitzung, sondern ihre Kontrollblöcke:

#auszug("include/remote/peer.h", "    friend bool operator==(const peer &a, const peer &b) noexcept {", zeilen: 3)

`owner_before` funktioniert auch für abgelaufene `weak_ptr` und ohne sie zu sperren. Zwei Peers derselben, längst geschlossenen Verbindung sind also immer noch gleich, und ein Server kann einen Abonnenten in seiner Liste wiederfinden und entfernen, ohne die Sitzung anzufassen (Test „peers of one connection compare equal“).

=== Wem was gehört

@abb-peer-besitz zeigt, wer eine Sitzung am Leben hält. Besitzend sind der Client, der seine aktuelle Sitzung hält, und die Coroutinen der Sitzung selbst: `session::run`, die Coroutinen, die eingehende Aufrufe bedienen, und ausgehende Aufrufe, solange sie auf ihre Antwort warten. All das endet, wenn die Verbindung endet und die laufenden Handler fertig sind. Was ein Nutzer aufbewahren kann, also der Peer, verweist nur schwach auf die Sitzung.

#figure(
  diagram(
    spacing: (8mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`client_impl`* \ #klein[`session_`]], name: <ci>, fill: hell(farbe.client), width: 30mm),
    node((1.5, 0), align(center)[Coroutine \ `session::run`], name: <run>, fill: hell(farbe.sitzung), stroke: (paint: farbe.sitzung, dash: "dashed"), width: 30mm),
    node((3, 0), align(center)[*`server_impl`* \ #klein[`sessions_`]], name: <si>, fill: hell(farbe.server), width: 30mm),
    node((1.5, 1.2), align(center)[*`session`* \ #klein[Verbindung, Tabellen]], name: <s>, fill: hell(farbe.sitzung), width: 30mm),
    node((0, 2.4), align(center)[Handler-Tabelle \ #klein[`shared_ptr<const …>`]], name: <t>, fill: hell(farbe.nutzer), width: 30mm),
    node((0, 3.6), align(center)[Handler `subscribe` \ #klein[fängt die Liste]], name: <h>, fill: hell(farbe.nutzer), width: 30mm),
    node((1.5, 3.6), align(center)[Abonnentenliste \ #klein[`vector<peer>`]], name: <l>, fill: hell(farbe.nutzer), width: 30mm),
    node((3, 3.6), align(center)[*`peer`* \ #klein[Wert in der Liste]], name: <p>, fill: hell(farbe.sitzung), width: 30mm),
    node((3, 1.2), align(center)[`incoming_call` \ #klein[mit `context`]], name: <ic>, fill: hell(farbe.sitzung), width: 30mm),
    edge(<ci>, <s>, "-|>", klein[client: \ besitzend], label-side: right),
    edge(<run>, <s>, "-|>"),
    edge(<si>, <s>, "--|>", klein[`weak_ptr`], label-side: left),
    edge(<s>, <t>, "-|>", klein[`handlers_`], label-side: right),
    edge(<t>, <h>, "-|>"),
    edge(<h>, <l>, "-|>"),
    edge(<l>, <p>, "-|>"),
    edge(<p>, <s>, "--|>", stroke: (paint: farbe.sitzung, thickness: 1.1pt, dash: "dashed"), klein[`weak_ptr`: \ kein Zyklus], label-side: right, label-pos: 0.5),
    edge(<ic>, <s>, "--|>", klein[`owner`], label-side: right),
  ),
  caption: [Besitz rund um eine Sitzung. Durchgezogen ist besitzend (`shared_ptr`), gestrichelt nicht besitzend. Wäre der Pfeil vom Peer zur Sitzung besitzend, schlösse er einen Zyklus über die Handler-Tabelle.],
) <abb-peer-besitz>

Der Zyklus im Bild ist kein ausgedachter: Ein Handler, der seine Abonnentenliste in einem `shared_ptr` fängt, liegt in der Handler-Tabelle, die jede Sitzung der Seite besitzt. Hielte der Peer seine Sitzung fest, besäße die Sitzung über Tabelle, Handler und Liste sich selbst, und keine Verbindung eines Abonnenten würde je freigegeben.

#entscheidung(
  [Der Peer verweist schwach auf seine Sitzung],
  lage: [Handler bewahren Peers über ihren Aufruf hinaus auf, etwa in Abonnentenlisten. Eine Verbindung soll trotzdem enden und freigegeben werden, wenn die Gegenseite geht.],
  optionen: [(a) `shared_ptr` auf die Sitzung: Jeder aufbewahrte Peer hielte Sitzung, Verbindung, Puffer und Socket am Leben, und über die Handler-Tabelle entstünden Zyklen. (b) Roher Zeiger: hängt, sobald die Sitzung fort ist. (c) `weak_ptr`: verlängert nichts; ein Aufruf sperrt ihn auf dem Strand und meldet `not_connected`, wenn die Sitzung fort ist.],
  wahl: [(c). Der Preis ist ein Sperren je Aufruf und ein Fehler, den der Aufrufer behandeln muss, statt einer stillen Speicherlücke.],
  beleg: [#ort("include/remote/peer.h", "std::weak_ptr<detail::session> session_;"), #ort("src/call.cpp", "std::shared_ptr<session> session_of("). Tests: „servers call clients through peers they kept“, „calls through a peer fail once its connection is closed“.],
)

== Rückrufe <kap-peer-rueckruf>

Ein Rückruf ist ein Aufruf, den ein Handler an die Gegenseite richtet, während deren eigener Aufruf noch auf seine Antwort wartet. Der Test „servers call back the client that called them“ zeigt den einfachsten Fall: Der Client ruft `greet` auf, und der Handler auf dem Server fragt den Client nach seinem Namen.

```cpp
// Server: der Handler nimmt den Kontext und gibt eine Coroutine zurück.
server.add_procedure(api::greet, [](remote::context &ctx) { return greet_caller(ctx.peer()); });

// Der Peer wird als Wert übergeben: Die Coroutine überlebt den Aufruf des Handlers.
asio::awaitable<std::string> greet_caller(remote::peer caller) {
    co_return "hello " + co_await caller.async_call(api::client_name(), asio::use_awaitable);
}

// Client, vor dem Verbinden:
client.add_procedure(api::client_name, [] { return std::string{"client"}; });
```

#figure(
  sequenz(
    (([Aufrufer], farbe.nutzer), ([Sitzung Client], farbe.sitzung), ([Sitzung Server], farbe.sitzung), ([Handler `greet`], farbe.server)),
    (
      (0, 1, [`client.async_call(greet())`]),
      (1, 2, [`[0, 7, "greet", []]`], farbe.transport),
      (2, 3, [`serve_request`, Handler läuft]),
      (3, 2, [`ctx.peer().async_call(client_name())`]),
      (2, 1, [`[0, 3, "client_name", []]`], farbe.transport),
      (1, 1, [Anfrage → eigene Handler-Tabelle], farbe.sitzung),
      (1, 1, [Handler `client_name` liefert `"client"`], farbe.sitzung),
      (1, 2, [`[1, 3, nil, "client"]`], farbe.transport),
      (2, 3, [msgid 3 in `calls_`: Handler wacht auf]),
      (3, 2, [`co_return "hello client"`]),
      (2, 1, [`[1, 7, nil, "hello client"]`], farbe.transport),
      (1, 0, [msgid 7 in `calls_` → Ergebnis]),
    ),
    breite: 3.6,
  ),
  caption: [Ein Rückruf. Beide Sitzungen tun dasselbe: Sie senden eigene Anfragen, ordnen Antworten über `calls_` zu und geben Anfragen der Gegenseite an ihre Handler.],
) <abb-rueckruf>

Auf dem Client geschieht dabei nichts Besonderes. Seine Sitzung liest weiter, während `greet` wartet, findet eine Anfrage statt einer Antwort und gibt sie an die eigene Handler-Tabelle. Das ist derselbe Code, der auf dem Server Anfragen bedient.

Die Nachrichten-IDs der beiden Richtungen stören sich nicht. Jede Sitzung vergibt die IDs ihrer eigenen Anfragen selbst. Eine Antwort trägt immer die ID einer Anfrage dieser Seite und wird in `calls_` gesucht, eine Anfrage immer eine ID der Gegenseite und landet in `incoming_`. Im Bild könnten beide Anfragen sogar dieselbe ID 7 tragen.

=== Warum Rückrufe nicht verklemmen

Ein Rückruf wartet auf eine Antwort, die über dieselbe Verbindung kommt, über die sein eigener Aufruf kam. Zwei Dinge könnten diese Antwort aufhalten.

*Ein blockierter Strand.* Ein Handler, der auf das Ergebnis seines Rückrufs blockierend wartet, etwa mit `future.get()`, hält den Strand seiner Verbindung. Die Antwort kommt aber genau auf diesem Strand an: Die Leseschleife kann sie nicht zustellen, solange der Handler den Strand nicht freigibt. Der Handler wartet ewig.

#vorsicht[Ein Handler, der die Gegenseite aufruft, wartet mit `co_await` auf das Ergebnis, nie blockierend: Die Antwort kommt auf dem Strand an, den ein blockierter Handler hält. Dasselbe gilt für die blockierenden Varianten `client.call(…)` und `stream::next()`, wenn der Thread, der sie ruft, den Executor der Verbindung betreibt.]

*Der Gegendruck.* Eine Sitzung bearbeitet höchstens `max_in_flight` Aufrufe der Gegenseite gleichzeitig und hört am Limit auf zu lesen (@kap-sitzung-gegendruck). Hörte sie auch dann auf, wenn ihre Handler auf Rückrufe warten, entstünde der Kreis aus @abb-peer-verklemmung: Die Antworten auf die Rückrufe lägen ungelesen im Bytestrom, die Handler würden nie fertig, und ihre Plätze würden nie frei.

#figure(
  diagram(
    spacing: (14mm, 14mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[Handler wartet auf die \ Antwort seines Rückrufs], name: <a>, fill: hell(farbe.nutzer), width: 44mm),
    node((2, 0), align(center)[Antwort liegt ungelesen \ im Bytestrom], name: <b>, fill: hell(farbe.transport), width: 44mm),
    node((2, 1.4), align(center)[Leser pausiert am Limit \ `max_in_flight`], name: <c>, fill: hell(farbe.sitzung), width: 44mm),
    node((0, 1.4), align(center)[Platz wird erst frei, \ wenn der Handler fertig ist], name: <d>, fill: hell(farbe.sitzung), width: 44mm),
    edge(<a>, <b>, "-|>"),
    edge(<b>, <c>, "-|>", klein[weil], label-side: left),
    edge(<c>, <d>, "-|>", klein[solange], label-side: left),
    edge(<d>, <a>, "-|>", klein[darum], label-side: left),
  ) + v(4mm) + block(width: 92%, inset: 7pt, radius: 3pt, stroke: 0.6pt + farbe.server, fill: hell(farbe.server),
    text(size: 9pt)[*So bricht `remote` den Kreis:* Der Leser pausiert nicht, solange eigene Aufrufe auf Antwort warten (`waiting_calls_ > 0`). Aufrufe über das Limit hinaus lehnt er dann mit `overloaded` ab, statt sie zu puffern.]),
  kind: image,
  caption: [Die Verklemmung, die ein naiver Gegendruck mit Rückrufen erzeugen würde.],
) <abb-peer-verklemmung>

Die Bedingung steht in einer Zeile:

#auszug("src/session.cpp", "bool session::must_pause_reading() const noexcept {", zeilen: 3, markiert: ("waiting_calls_ == 0",))

Solange diese Seite auf eigene Antworten wartet, liest sie weiter. Aufrufe der Gegenseite, die am Limit ankommen, finden dann keinen Platz und werden abgelehnt: Anfragen mit `overloaded`, das zu `retryable` und `not_executed` gehört (@kap-fehler-bedingungen), Benachrichtigungen, die man nicht ablehnen kann, werden verworfen. Das hält den Speicher begrenzt und hat eine zweite gute Folge: Ein verschachtelter Aufruf zurück in eine Seite, die am Limit ist, scheitert, statt auf einen Platz zu warten, den sein eigener Aufrufer belegt. Der Test „calls beyond max_in_flight are refused while the connection waits for a response“ prüft genau das mit `max_in_flight = 1`: `greet` belegt den einzigen Platz und ruft zurück, ein weiterer Aufruf des Clients wird abgelehnt, und `greet` kommt trotzdem durch.

#erklaeren[Rückrufe verklemmen nicht, weil eine Seite nie aufhört zu lesen, solange sie selbst auf Antworten wartet. Nur so können die Antworten ihrer Rückrufe ankommen. Am Limit lehnt sie neue Aufrufe deshalb ab, statt sie zurückzuhalten.]

== Prozeduren auf dem Client

Ein Client registriert Prozeduren wie ein Server, mit denselben Überladungen von `add_procedure`, auch der mit Executor. Er muss es tun, bevor er sich zum ersten Mal verbindet:

#auszug("src/client.cpp", "void client_impl::add_handler(std::string_view name, procedure_handler &&handler) {", zeilen: 18, markiert: ("add_builtin_handlers(handlers_);",))

`async_connect` und `attach` rufen zuerst `freeze_handlers()` auf. Das fügt die eingebauten Handler hinzu, also `remote::procedures` (@kap-server-introspektion), und verschiebt die Tabelle in einen `shared_ptr<const handler_table>`. Danach ändert sie sich nie mehr, und jede Sitzung des Clients, auch jede neue nach einem Wiederverbinden, liest sie ohne Lock. Der Mutex schützt nur die Zeit davor, in der `add_procedure` und das erste Verbinden auf verschiedenen Threads laufen können.

Warum nicht auch später? Eine Tabelle, die sich ändern kann, während Sitzungen in ihr suchen, bräuchte für jede Suche einen Lock oder eine Kopie je Sitzung. Und `remote::procedures` listet die Prozeduren einer Seite einmal, beim Einfrieren; eine spätere Prozedur fehlte in der Liste. Ein Client, der nach dem Verbinden etwas registriert, bekommt daher eine `std::logic_error`, wie ein Server nach `start()`.

== Anwendungsfälle

*Ereignisse melden.* Ein Server merkt sich die Peers seiner Abonnenten und benachrichtigt sie später. Weil Handler verschiedener Verbindungen auf verschiedenen Threads laufen können, braucht die Liste einen Mutex, sobald der `io_context` mehrere Threads hat:

```cpp
inline constexpr remote::procedure<"subscribe", void()> subscribe;
inline constexpr remote::procedure<"on_event", void(std::string)> on_event;

client.add_procedure(on_event, [](const std::string &event) { std::cout << event << '\n'; });

std::vector<remote::peer> subscribers;
server.add_procedure(subscribe, [&](remote::context &ctx) { subscribers.push_back(ctx.peer()); });

// Später:
for (const remote::peer &subscriber : subscribers) {
    subscriber.notify(on_event("disk full"));
}
```

`notify` meldet keinen Fehler; die Benachrichtigung an einen Abonnenten, dessen Verbindung zu ist, verfällt. Wer tote Abonnenten aufräumen will, ruft stattdessen mit `async_call` auf und entfernt den Peer bei `not_connected`. Peers derselben Verbindung sind gleich, so lässt sich ein Abonnent auch wiederfinden.

*Zurückfragen.* Ein Handler fragt während seines Aufrufs bei der Gegenseite nach, wie `greet` oben. Er muss dafür ein Awaitable liefern und mit `co_await` warten.

*Die Gegenseite erkunden.* Jede Seite bietet `remote::procedures` an. Ein Server kann so über den Peer fragen, welche Prozeduren ein Client anbietet (Test „clients list the procedures they serve to their server“):

```cpp
server.add_procedure(ask_back, [](remote::context &ctx) { return procedures_of(ctx.peer()); });
```

*Einen Stream beim Client öffnen.* Ein Peer öffnet Streams wie ein Client (@kap-streams-leser). Der Handler `sum_of_count` öffnet `count` auf dem Client und summiert die Elemente (Test „peers open streams on the other side of their connection“):

```cpp
server.add_procedure(api::sum_of_count,
                     [](const remote::context &ctx, int n) { return sum(ctx.peer().open(api::count(n))); });
```

#merke[Der Kontext gehört zum Aufruf, der Peer zur Verbindung. Den Kontext liest ein Handler, solange er läuft; den Peer darf er behalten. Ein Peer hält seine Verbindung nicht am Leben, und Aufrufe über ihn gehen genau einmal hinaus.]

#fragen(
  [Worin unterscheiden sich Client und Server seit 0.4.0 noch, und worin nicht mehr?],
  [Woran erkennt `remote`, ob ein Handler den Kontext bekommt, und was kostet das zur Laufzeit?],
  [Wie lange ist ein Kontext gültig, und warum darf ein asynchroner Handler ihn als Referenzparameter nehmen?],
  [Was passiert bei einem Abbruch mit einem asynchronen Handler, und was mit einem synchronen auf einem Thread-Pool?],
  [Warum hält ein Peer seine Sitzung nur über einen `weak_ptr`? Welcher Zyklus entstünde sonst?],
  [Warum wird ein Aufruf über einen Peer nie wiederholt, auch wenn die Prozedur idempotent ist?],
  [Warum stören sich die Nachrichten-IDs der beiden Richtungen nicht?],
  [Welche zwei Verklemmungen drohen bei Rückrufen, und wie verhindert `remote` die eine und der Nutzer die andere?],
)
