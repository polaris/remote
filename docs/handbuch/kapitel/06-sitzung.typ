#import "../../vorlage.typ": *

= Die Sitzung <kap-sitzung>

Eine Sitzung (`detail::session`) ist eine Verbindung, gesehen von einem ihrer Enden. Sie schickt die Aufrufe dieser Seite und ordnet ihnen die Antworten zu, und sie nimmt die Aufrufe der anderen Seite an und lässt ihre Handler laufen. Bis 0.3.0 hatte jede Seite dafür ihren eigenen Code: Der Client schickte Aufrufe und ordnete in `receive_responses` die Antworten zu, der Server las Anfragen und rief Handler. Seit 0.4.0 rufen beide Seiten einander, und alles, was eine Verbindung über ihre Bytes hinaus ausmacht, steht in dieser einen Klasse: Nachrichten-IDs, Abbruch, Gegendruck, Auslaufen und das Ende der Verbindung.

Die Sitzung liegt zwischen den Endpunkten und der Verbindung. Über ihr stehen `client`, `server` und `peer`, deren Operationen Aufrufe starten (@kap-client-op, @kap-peer). Unter ihr liegt die Verbindung aus @kap-verbindung, die nur Nachrichten liest und schreibt.

== Eine Klasse für beide Enden

#auszug("include/remote/detail/session.h", "/// One connection, seen the same way from both of its ends:", zeilen: 7)

Eine Sitzung hat zwei Hälften (@abb-sitzung-zwei). Die *ausgehende* Hälfte führt in `calls_` die Aufrufe, die diese Seite gemacht hat und deren Antworten noch ausstehen, nach Nachrichten-ID. Die *eingehende* Hälfte führt in `incoming_` die Anfragen der anderen Seite, deren Handler gerade laufen. Jede Seite vergibt die IDs ihrer eigenen Aufrufe selbst, und beide Sitzungen beginnen bei 0. Trotzdem kommt nichts durcheinander: Eine Anfrage landet immer in der eingehenden Hälfte des Empfängers, eine Antwort immer in seiner ausgehenden. Die ID 0 des Clients und die ID 0 des Servers leben in verschiedenen Tabellen.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let seite(x, titel, oben, unten, c) = {
      rect((x, -0.45), (x + 4.4, 4.45), fill: hell(c), stroke: 0.7pt + c, radius: 0.1)
      content((x + 2.2, 4.12), text(size: 8.5pt, weight: "bold", titel))
      rect((x + 0.25, 2.2), (x + 4.15, 3.7), fill: white, stroke: 0.5pt + luma(140), radius: 0.05)
      content((x + 2.2, 2.95), text(size: 7.5pt, oben))
      rect((x + 0.25, 0.0), (x + 4.15, 1.5), fill: white, stroke: 0.5pt + luma(140), radius: 0.05)
      content((x + 2.2, 0.75), text(size: 7.5pt, unten))
    }
    seite(0, [Sitzung des Clients], align(center)[*ausgehend:* `calls_` \ 0 → Aufruf von `greet`], align(center)[*eingehend:* `incoming_` \ 0 → Handler `client_name`], farbe.client)
    seite(11.4, [Sitzung des Servers], align(center)[*eingehend:* `incoming_` \ 0 → Handler `greet`], align(center)[*ausgehend:* `calls_` \ 0 → Aufruf von `client_name`], farbe.server)
    let pfeil(y, von, nach, body, gestrichelt, oben) = {
      line((von, y), (nach, y), mark: (end: ">", fill: black),
        stroke: if gestrichelt { (paint: black, dash: "dashed", thickness: 0.7pt) } else { 0.7pt })
      content((7.9, if oben { y + 0.12 } else { y - 0.12 }), anchor: if oben { "south" } else { "north" }, text(size: 7.5pt, body))
    }
    pfeil(3.25, 4.15, 11.65, [*1* Anfrage `[0, 0, "greet", []]`], false, true)
    pfeil(2.65, 11.65, 4.15, [*4* Antwort `[1, 0, nil, "hello client"]`], true, false)
    pfeil(1.05, 11.65, 4.15, [*2* Anfrage `[0, 0, "client_name", []]`], false, true)
    pfeil(0.45, 4.15, 11.65, [*3* Antwort `[1, 0, nil, "client"]`], true, false)
  }),
  caption: [Zwei Sitzungen, eine an jedem Ende. Der Client ruft `greet`, dessen Handler den Client über den Peer zurückruft. Beide Aufrufe haben die ID 0, aus zwei Zählern: Eine Anfrage landet in `incoming_` des Empfängers, eine Antwort in seinen `calls_`.],
) <abb-sitzung-zwei>

Client und Server unterscheiden sich nur darin, wie sie Sitzungen anlegen und was sie mit ihnen tun, wenn sie enden:

- Ein *Client* hat höchstens eine Sitzung, auf seinem Strand. `connect` und `attach` ersetzen sie in `replace_session`; die alte Sitzung wird geschlossen und lässt ihre wartenden Aufrufe scheitern. Endet die Sitzung, trägt der Client sie aus und verbindet sich gegebenenfalls neu (@kap-client-wiederverbinden). #ort("src/client.cpp", "auto s = std::make_shared<session>(self->strand_, std::move(stream), self->shared_handlers_, self->options_);")
- Ein *Server* legt für jede angenommene oder übergebene Verbindung eine Sitzung auf einem neuen Strand an und führt sie in `sessions_`, bis sie endet (@kap-server-serve). #ort("src/server.cpp", "auto s = std::make_shared<session>(boost::asio::make_strand(executor_), std::move(stream), shared_handlers_,")

Beide geben der Sitzung ihre Handler-Tabelle mit, eingefroren und geteilt (@kap-server-typloeschung). Wie alle langlebigen Coroutinen von `remote` ist `run` statisch und hält die Sitzung über ihren Parameter `self` am Leben (@kap-lebensdauer-coroutinen); Client und Server halten sie zusätzlich in ihrem Completion Handler.

#entscheidung(
  [Eine Klasse für beide Enden],
  lage: [Bis 0.3.0 hatten Client und Server je eigenen Code für ihre Verbindungen, eine Hälfte jeder. Seit 0.4.0 bedient auch der Client Prozeduren, und ein Handler auf dem Server ruft den Client zurück.],
  optionen: [(a) Beiden Seiten die fehlende Hälfte geben: zweimal ähnlicher Code für Nachrichten-IDs, Abbruch und Gegendruck, mit zweimal denselben Fehlern. (b) Eine Klasse für eine Verbindung mit beiden Hälften; Client und Server unterscheiden sich nur darin, wie sie Sitzungen anlegen.],
  wahl: [(b). Jede Regel dieses Kapitels gibt es einmal und für beide Richtungen. Ein Client, der eine Anfrage für eine Prozedur bekommt, die er nicht hat, antwortet mit `unknown_procedure`, wie ein Server, statt sie zu übergehen.],
  beleg: [#ort("include/remote/detail/session.h", "class session : public std::enable_shared_from_this<session> {"). Tests: „servers call back the client that called them“, „clients answer calls to procedures they do not serve with unknown_procedure“.],
)

== Der Zustand

Eine Sitzung besitzt ihre Verbindung `conn_` und teilt die Handler-Tabelle `handlers_` mit ihrem Endpunkt. Aus den Optionen übernimmt sie `call_timeout_`, `max_in_flight_` (mindestens 1) und `stream_window_`. Der Rest ist ihr eigener Zustand:

#auszug("include/remote/detail/session.h", "    // A call or stream that this side made, by message ID.", bis: "    boost::asio::steady_timer drained_;")

Die Sitzung ist wie die Verbindung *nicht threadsicher*. Alles an ihr läuft auf dem Strand der Verbindung, auch die Handler der eingehenden Aufrufe, sofern sie keinen eigenen Executor haben (@kap-server-executor). Wer von außen kommt, ein Aufruf über einen Peer etwa, wechselt zuerst auf diesen Strand (@kap-nebenlaeufigkeit). Locks gibt es deshalb keine.

#figure(
  diagram(
    spacing: (6mm, 11mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node((0, 0), align(left)[
      *Ausgehende Aufrufe* \
      #klein[`calls_`: ID → `pending_call*`, \ `nullptr`, wenn aufgegeben] \
      #klein[`waiting_calls_`: Aufrufe, die warten] \
      #klein[`next_msgid_`: die nächste ID]
    ], name: <aus>, fill: hell(farbe.client), width: 50mm),
    node((2, 0), align(left)[
      *Eingehende Aufrufe* \
      #klein[`handlers_`: die Handler-Tabelle] \
      #klein[`incoming_`: ID → `incoming_call*`] \
      #klein[`in_flight_`: belegte Plätze] \
      #klein[`credit_waiters_`: Streams ohne Kredit]
    ], name: <ein>, fill: hell(farbe.server), width: 50mm),
    node((1, 1), align(center)[
      *Leser* (`run`) \
      #klein[`must_pause_reading()`] \
      #klein[`read_gate_`, `reader_paused_`]
    ], name: <les>, fill: hell(farbe.sitzung), width: 40mm),
    node((2, 2), align(center)[
      *Auslaufen* \
      #klein[`draining_`, `drained_`]
    ], name: <dr>, fill: hell(farbe.fehler), width: 40mm),
    node((0, 2), align(center)[
      *Verbindung* `conn_` \
      #klein[lesen, senden, schließen]
    ], name: <conn>, fill: hell(farbe.transport), width: 40mm),
    edge(<aus>, <les>, "-|>", klein[`waiting_calls_ > 0`: \ weiterlesen], label-side: right),
    edge(<ein>, <les>, "-|>", klein[am Limit: \ pausieren], label-side: left),
    edge(<ein>, <dr>, "-|>", klein[`in_flight_ = 0`: \ schließen], label-side: left),
    edge(<les>, <conn>, "-|>", klein[`receive()`], label-side: right),
    edge(<dr>, <conn>, "-|>", klein[`close_when_written()`], label-side: right),
  ),
  caption: [Der Zustand einer Sitzung. Die Zähler der beiden Hälften entscheiden, ob der Leser pausiert, und `in_flight_` entscheidet, wann eine auslaufende Sitzung schließt.],
) <abb-sitzung-zustand>

`read_gate_` und `drained_` sind Timer, die nie ablaufen: Sie laufen bis `time_point::max()`, und wer auf sie wartet, wird nur durch `cancel()` geweckt. Das ist dasselbe Muster wie beim Timer eines Aufrufs (@kap-client-timer): ein Signal, auf das eine Coroutine mit `co_await` warten kann. `wake()` ruft dieses `cancel()` auf und schluckt Ausnahmen, denn es läuft auch, während Aufrufe zerstört werden, und darf dort nicht werfen.

Die Tabelle zeigt, welches Ereignis welchen Teil des Zustands ändert. Die folgenden Abschnitte gehen die Zeilen einzeln durch.

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Ereignis][Änderung],
    [`start_call`, `start_stream`], [neue ID in `calls_`, `waiting_calls_` + 1, Leser wecken],
    [Antwort kommt (`on_response`)], [Eintrag aus `calls_` entfernen, die ID ist frei; wartete der Aufruf noch: `waiting_calls_` − 1, `complete()`],
    [Aufruf aufgegeben (`end_call`)], [Eintrag behält die ID, aber `call = nullptr`; `waiting_calls_` − 1],
    [Anfrage mit Platz (`dispatch`)], [`incoming_call` belegt einen Platz: `in_flight_` + 1; Eintrag in `incoming_`],
    [Anfrage ohne Platz], [ablehnen mit `overloaded` oder `shutting_down`; nichts wird eingetragen. Warten schon `max_queued_refusals` Ablehnungen auf das Schreiben: die Verbindung beenden],
    [Handler fertig (`serve_request`)], [Eintrag aus `incoming_` entfernen; die Antwort übernimmt den Platz],
    [Antwort geschrieben], [Platz frei: `in_flight_` − 1, Leser wecken; beim Auslaufen und null: `drained_` wecken],
    [`drain()`], [`draining_ = true`, `watch_drain` starten],
    [Verbindung endet (`run`)], [`calls_` leeren, wartende Aufrufe scheitern; Handler in `incoming_` abbrechen],
  ),
  caption: [Welches Ereignis welchen Teil des Zustands einer Sitzung ändert.],
) <tab-sitzung-ereignisse>

== Die Leseschleife

#auszug("src/session.cpp", "boost::asio::awaitable<boost::system::error_code> session::run(std::shared_ptr<session> self) {", markiert: ("while (self->must_pause_reading()) {", "self->dispatch(co_await self->conn_->receive());", "self->fail_pending_calls(reason);"))

`run` liest Nachrichten und gibt jede an `dispatch`, bis die Verbindung endet. Vor jedem Lesen fragt es `must_pause_reading()`, ob es am Limit der Aufrufe in Bearbeitung warten muss (@kap-sitzung-gegendruck); dann wartet es auf `read_gate_`. `as_tuple` macht aus dem geweckten Warten, das mit `operation_aborted` endet, einen Rückgabewert statt einer Ausnahme. Wurde die Sitzung geschlossen, während der Leser wartete, endet die Schleife mit `operation_aborted`.

Jeder Fehler beendet die Schleife. Ein `system_error` bringt seinen Code mit: einen Transportfehler, `message_too_large` oder `protocol_error` aus der Verbindung, `too_many_refusals` aus `refuse` (@kap-sitzung-ablehnungen). Jede andere Ausnahme übersetzt `error_code_for`, `bad_alloc` etwa in `not_enough_memory`. Wirft ein Strom beim Starten des Lesens, macht schon `any_stream` daraus den Fehler, mit dem das Lesen endet, denn diese Ausnahme entstünde außerhalb des Rumpfs der Coroutine (@kap-verbindung-strom-ausnahmen). Ist vorher ein Schreibvorgang gescheitert, zählt dessen Fehler, denn dann endete das Lesen nur, weil die Verbindung geschlossen wurde (@kap-fehler-verbindung). Danach räumt `run` auf und gibt den Grund zurück (@kap-sitzung-ende).

#auszug("src/session.cpp", "void session::dispatch(msgpack::object_handle handle) {", markiert: ("if (draining_ || in_flight_ >= max_in_flight_) {", "incoming_.try_emplace(req->msgid, call.get());"))

`dispatch` läuft für jede Nachricht vollständig durch, bevor `run` die nächste liest. Es startet Handler, wartet aber nicht auf sie. Nachrichten werden also in der Reihenfolge behandelt, in der sie ankommen, und die Tests verlassen sich darauf: Ist die Antwort auf `ping` da, läuft der Handler eines zuvor geschickten Aufrufs schon. `parse_message` wirft `protocol_error` für alles, was kein msgpack-rpc ist (@kap-protokoll-zerlegen); das beendet nur diese eine Sitzung (Test „malformed input closes only the offending connection“).

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Nachricht][Bedingung][Folge],
    [Antwort], [–], [`on_response`: zum wartenden Aufruf in `calls_` (@kap-sitzung-ausgehend)],
    [Anfrage], [Platz frei, kein Auslaufen], [`incoming_call` anlegen, in `incoming_` eintragen, `start` (@kap-sitzung-eingehend)],
    [Anfrage], [am Limit oder beim Auslaufen], [`refuse`: Fehlerantwort `overloaded` oder `shutting_down`],
    [`remote.cancel`, `remote.credit`, `remote.item`], [immer], [`on_cancel`, `on_credit`, `on_item`],
    [andere Benachrichtigung], [Platz frei, kein Auslaufen], [`incoming_call` anlegen, ohne Eintrag; `start`],
    [andere Benachrichtigung], [am Limit oder beim Auslaufen], [verwerfen: Es gibt keine Antwort, mit der sie sich ablehnen ließe],
  ),
  caption: [Was `dispatch` mit einer Nachricht tut.],
) <tab-dispatch>

== Ausgehende Aufrufe <kap-sitzung-ausgehend>

Ein Aufruf beginnt in der Operation, die `async_call` startet. Auf dem Strand fragt `call_state::send` sein Ziel nach der Sitzung: beim Client nach der aktuellen, beim Peer nach der, auf die er schwach verweist. Gibt es keine, scheitert der Versuch mit `not_connected`. Sonst übergibt er der Sitzung sein `pending_call` (@kap-client-op):

#auszug("include/remote/detail/call.h", "/// A call or a stream that this side makes, while it waits for its response.", bis: "};")

`pending_call` ist der Teil eines Aufrufs, den die Sitzung kennt. Er liegt in `call_state`, das sich nicht bewegt, und die Sitzung verweist per Adresse darauf, solange der Aufruf eingetragen ist (@kap-lebensdauer). `signal` ist zugleich Frist und Wecker: Der Timer läuft bis zur Frist des Aufrufs, und `complete()` bricht das Warten früher ab, wenn die Antwort da ist.

=== Einen Aufruf starten

#auszug("src/session.cpp", "void session::start_call(pending_call &call, std::string_view method, outgoing_message request,", markiert: ("const std::uint32_t msgid = allocate_msgid();", "request.header = pack_request_header(msgid, method);", "wake_reader();"))

`start_call` setzt die Frist: die Zeitgrenze des Aufrufs oder sonst `call_timeout` aus den Optionen (@kap-client-fristen). Dann vergibt es eine ID und packt für sie den Kopf der Anfrage. Die Argumente sind schon serialisiert, seit der Aufruf gebunden wurde, und gehen als Nutzlast dahinter, ohne Kopie (@kap-verbindung-senden); ein Aufruf, der wiederholt werden darf, teilt sie zwischen seinen Versuchen, und jeder Versuch bekommt einen neuen Kopf mit neuer ID (@kap-client-wiederholen). Erst wird der Aufruf eingetragen, dann gesendet: Scheitert das Senden, weil kein Speicher mehr da ist, wird der Eintrag zurückgenommen. Zuletzt weckt `start_call` den Leser, falls der am Limit pausiert, denn nur er kann die Antwort liefern (@kap-sitzung-gegendruck).

#auszug("src/session.cpp", "std::uint32_t session::allocate_msgid() {")

Bis 0.3.0 vergab der Client IDs mit einem atomaren Zähler und ließ einen Aufruf mit `msgid_in_use` scheitern, wenn seine ID noch belegt war. Heute läuft die Vergabe auf dem Strand der Sitzung, der Zähler braucht nicht atomar zu sein, und eine belegte ID wird einfach übersprungen. Bei $2^32$ IDs ist die nächste fast immer frei; belegt sein kann sie erst, nachdem der Zähler einmal herumgelaufen ist. Die Tests stellen den Zähler dafür mit `set_next_msgid` zurück.

#figure(
  sequenz(
    (([Aufrufer], farbe.client), ([Sitzung A], farbe.sitzung), ([Sitzung B], farbe.sitzung), ([Handler], farbe.nutzer)),
    (
      (0, 1, [`start_call`]),
      (1, 1, [ID 7 in `calls_`], farbe.sitzung),
      (1, 2, [`[0, 7, "add", [1, 2]]`], farbe.protokoll),
      (2, 2, [Platz, `incoming_[7]`], farbe.sitzung),
      (2, 3, [`serve_request`]),
      (3, 3, [rechnet `1 + 2`], farbe.nutzer),
      (3, 2, [Ergebnis `03`]),
      (2, 2, [`incoming_` ohne 7], farbe.sitzung),
      (2, 1, [`[1, 7, nil, 3]`], farbe.protokoll),
      (2, 2, [geschrieben: Platz frei], farbe.sitzung),
      (1, 1, [`calls_` ohne 7], farbe.sitzung),
      (1, 0, [`complete()`]),
    ),
    breite: 3.9,
    abstand: 0.62,
  ),
  caption: [Ein Aufruf durch zwei Sitzungen. Die ID 7 ist in A belegt, bis die Antwort kommt; der Platz in B, bis die Antwort geschrieben ist.],
) <abb-sitzung-aufruf>

=== Die Antwort

#auszug("src/session.cpp", "void session::on_response(const response &resp, msgpack::object_handle handle) {", markiert: ("calls_.erase(it);", "return;   // the late response to a call given up on"))

Eine Antwort, deren ID nicht in `calls_` steht, hat niemand erwartet; sie wird übergangen. Sonst gibt die Antwort ihre ID frei, ob der Aufruf noch wartet oder nicht. Wartet er, bekommt er das Ergebnis samt dem Handle, das die Zone besitzt, in die das Ergebnis zeigt (@kap-lebensdauer-msgpack), oder einen Fehler, den `make_exception` aus dem Fehlerobjekt der Antwort baut (@kap-client-ergebnis). `complete()` setzt `done` und weckt die Operation, die auf `signal` wartet. Das Umwandeln des Ergebnisses in den Rückgabetyp geschieht erst dort, in der Operation des Aufrufs.

=== Aufgeben

Ein Aufruf kann enden, bevor seine Antwort da ist: Er wird abgebrochen, oder seine Frist läuft ab. Dann ruft `call_state::end_wait` die Sitzung (#ort("src/call.cpp", "session_->abandon_call(call_);")):

#auszug("src/session.cpp", "void session::abandon_call(pending_call &call) noexcept {", zeilen: 22, markiert: ("it->second.call = nullptr;",))

`end_call` trägt den Aufruf aus, *ohne die ID freizugeben*. Der Eintrag bleibt mit `call = nullptr` stehen, bis die Antwort kommt, und die kommt, denn die andere Seite beantwortet jede Anfrage, auch eine abgebrochene (@kap-sitzung-abbruch). Erst `on_response` entfernt ihn. `abandon_call` schickt danach `remote.cancel`, damit die andere Seite ihren Handler abbricht. Auch der Destruktor von `call_state` ruft `end_call`, wenn sein Aufruf noch wartet, etwa weil der `io_context` mit ihm zerstört wird.

`end_call` prüft, ob der Eintrag wirklich zu diesem Aufruf gehört: Ein Aufruf, dessen Start scheiterte, kann in `msgid` die ID eines anderen Aufrufs tragen. Und es fordert nichts an, sondern setzt nur einen Zeiger; deshalb kann es `noexcept` sein, was ein Destruktor verlangt.

#figure(
  sequenz(
    (([Aufrufer], farbe.client), ([Sitzung A], farbe.sitzung), ([Sitzung B], farbe.sitzung)),
    (
      (0, 1, [Aufruf 1: `delay(100)`, 10 ms]),
      (1, 2, [`[0, 7, "delay", [100]]`], farbe.protokoll),
      (0, 0, [Frist vorbei: `timed_out`], farbe.fehler),
      (0, 1, [`abandon_call`]),
      (1, 1, [`calls_[7]` = `nullptr`], farbe.sitzung),
      (1, 2, [`remote.cancel [7]`], farbe.protokoll),
      (none, none, [der Test stellt den Zähler wieder auf 7]),
      (0, 1, [Aufruf 2: `delay(200)`]),
      (1, 1, [7 belegt: ID 8], farbe.sitzung),
      (1, 2, [`[0, 8, "delay", [200]]`], farbe.protokoll),
      (2, 1, [`[1, 7, Fehler, nil]`], farbe.protokoll),
      (1, 1, [verworfen, 7 wieder frei], farbe.sitzung),
      (2, 1, [`[1, 8, nil, 200]`], farbe.protokoll),
      (1, 0, [Ergebnis 200 für Aufruf 2]),
    ),
    breite: 5.0,
    abstand: 0.62,
  ),
  caption: [Eine späte Antwort, wie im Test „message IDs of abandoned calls are not reused before their responses arrive“. Die ID 7 bleibt belegt, bis ihre Antwort kommt; Aufruf 2 bekommt 8 und nicht die Antwort von Aufruf 1.],
) <abb-msgid>

#entscheidung(
  [IDs reservieren bis zur späten Antwort],
  lage: [Ein aufgegebener Aufruf bekommt trotzdem eine Antwort. Bis 0.3.0 wurde er sofort ausgetragen. Hatte ein neuer Aufruf inzwischen dieselbe ID bekommen, weil der Zähler herumgelaufen war, hielt der Client die späte Antwort für dessen Antwort, und der neue Aufruf bekam ein fremdes Ergebnis.],
  optionen: [(a) Sofort austragen und hoffen, dass der Zähler nicht so schnell herumkommt. (b) Eine Generation in jede Nachricht schreiben. Das kennt msgpack-rpc nicht, andere Implementierungen verstünden es nicht. (c) Die ID belegt lassen, bis die Antwort kommt, und belegte IDs bei der Vergabe überspringen.],
  wahl: [(c). Es kostet einen Eintrag je aufgegebenem Aufruf, bis seine Antwort kommt. Antwortet die andere Seite nie, bleibt die ID bis zum Ende der Verbindung belegt; bei $2^32$ IDs fällt das nicht ins Gewicht. Nebenbei muss `end_call` nichts anfordern und kann nicht scheitern.],
  beleg: [#ort("src/session.cpp", "void session::end_call(const pending_call &call) noexcept {"). Tests: „message IDs of abandoned calls are not reused before their responses arrive“, „calls skip message IDs that are still in use“, „late responses to timed-out calls are discarded“, „late responses to cancelled calls are discarded“.],
)

Ein Stream ist für die ausgehende Hälfte ein Aufruf mit langer Antwort: Er ist unter seiner ID eingetragen, bis die Antwort ihn beendet, und `owner` hält ihn so lange am Leben (@kap-sitzung-streams).

== Eingehende Aufrufe <kap-sitzung-eingehend>

Für jeden Aufruf der anderen Seite, der einen Platz findet, legt `dispatch` eine `incoming_call` an:

#auszug("include/remote/detail/session.h", "    const std::weak_ptr<session> owner;", bis: "    std::weak_ptr<void> unwritten_items;")

- `owner` verweist schwach auf die Sitzung. Daraus entsteht der Peer, mit dem ein Handler die andere Seite ruft, und ein Peer hält die Verbindung nicht am Leben (@kap-peer-lebensdauer).
- `message` besitzt die Zone, in die `method` und `params` zeigen. Die Argumente werden erst im Handler umgewandelt, und bis dahin muss die Zone leben (@kap-lebensdauer-msgpack).
- `context` ist der Kontext, den ein Handler bekommt, wenn er einen `remote::context &` nimmt (@kap-peer-kontext).
- `cancellation` und `cancelled` dienen dem Abbruch (@kap-sitzung-abbruch), `credit`, `credit_signal` und `unwritten_items` einem Stream, den diese Seite liefert (@kap-streams-schreiber, @kap-streams-schreibfenster). Auf `unwritten_items` verweist ein Token, das den Aufruf über `weak_from_this()` erreicht; dafür erbt `incoming_call` von `enable_shared_from_this`.
- `place` ist der Platz des Aufrufs unter den Aufrufen in Bearbeitung (@kap-sitzung-gegendruck).

#auszug("src/session.cpp", "incoming_call::incoming_call(session &owner_session, msgpack::object_handle message_handle,", markiert: ("owner_session.begin_in_flight();", "s->end_in_flight();"))

Der Konstruktor belegt einen Platz und legt das Token an, das ihn wieder freigibt: einen `shared_ptr<void>` ohne Objekt, dessen Deleter `end_in_flight()` ruft. Scheitert schon das Anlegen des Kontrollblocks, ruft `shared_ptr` den Deleter selbst, und der Platz ist sofort wieder frei. Der Deleter hält die Sitzung nur schwach, denn eine Antwort kann noch geschrieben oder verworfen werden, wenn die Sitzung schon zerstört ist.

`dispatch` trägt eine Anfrage sofort in `incoming_` ein, denn die nächste Nachricht kann schon ihr `remote.cancel` sein. Benutzt die andere Seite eine ID, deren Handler noch läuft, behält `try_emplace` den ersten Eintrag; die zweite Anfrage wird trotzdem bedient, lässt sich aber nicht abbrechen. Benachrichtigungen werden nie eingetragen, denn sie haben keine ID, unter der man sie abbrechen könnte.

=== Jeder Aufruf in seiner eigenen Coroutine

#auszug("src/session.cpp", "void session::start(std::shared_ptr<incoming_call> call) {")

Jeder Aufruf läuft in einer eigenen Coroutine. Wartet ein Handler, etwa auf einen Timer oder einen Rückruf, laufen die Aufrufe hinter ihm weiter, und ihre Antworten gehen hinaus, sobald sie fertig sind, in beliebiger Reihenfolge (Test „responses of asynchronous handlers arrive as they complete“). Die Antwort trägt die ID der Anfrage; die Reihenfolge braucht niemand.

Eine Anfrage bekommt den Cancellation Slot ihres Signals: Ein Abbruch erreicht so die Operation, auf die der Handler gerade wartet. Der Slot zeigt in die `incoming_call`, deshalb hält der Completion Handler der Coroutine die `incoming_call` fest, bis die Coroutine fertig ist. Kann die Coroutine nicht gestartet werden, weil kein Speicher da ist, trägt `start` die Anfrage wieder aus. Sonst erreichte ein `remote.cancel` später einen Aufruf, den es nicht mehr gibt.

=== Eine Anfrage bedienen

#auszug("src/session.cpp", "boost::asio::awaitable<void> session::serve_request(std::shared_ptr<session> self,", markiert: ("const auto it = self->handlers_->find(call->method);", "msgpack::sbuffer result = co_await std::move(invocation);", "response.keep_alive = std::move(call->place);"))

`serve_request` sucht den Handler in der Handler-Tabelle, nach dem Namen als `std::string_view`, ohne einen String anzulegen. Der typgelöschte Handler wandelt die Argumente um, ruft die Funktion des Nutzers und serialisiert ihr Ergebnis (@kap-server-typloeschung). Die Sitzung packt nur noch den Kopf der Antwort, das Ergebnis folgt als Nutzlast. Fehler werden zu Fehlerantworten:

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Fall][Fehlercode][Meldung],
    [kein Handler unter dem Namen], [`unknown_procedure`], [`unknown procedure '…'` mit dem Namen],
    [Argumente passen nicht], [`invalid_arguments`], [der Text der Ausnahme],
    [Handler wirft eine `std::exception`], [`procedure_failed`], [`what()`],
    [Handler wirft etwas anderes], [`procedure_failed`], [`unknown exception`],
  ),
  caption: [Die Fehlerantworten von `serve_request`.],
) <tab-sitzung-fehler>

Der Kontext lebt in der `incoming_call`, und die hält der Frame der Coroutine über ihren Parameter `call`. Er bleibt deshalb gültig, solange ein asynchroner Handler wartet, und zwar ohne dass der Handler etwas dafür tun muss (Test „the context stays valid while an asynchronous handler waits“).

Jede Anfrage wird beantwortet, auch eine abgebrochene: Erst die Antwort gibt auf der anderen Seite die ID frei (@kap-sitzung-ausgehend). Die Antwort übernimmt den Platz in `keep_alive`, und `scope_exit` trägt die Anfrage aus `incoming_` aus, wie auch immer die Coroutine endet; danach gibt es nichts mehr abzubrechen.

`serve_notification` ist dieselbe Coroutine ohne Antwort. Fehler schluckt sie, denn niemand erführe von ihnen, und eine Benachrichtigung ohne Handler verfällt still.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let t = (4.0, 10.0, 14.6)
    let namen = ([Anfrage gelesen], [Handler fertig], [Antwort geschrieben])
    for (i, x) in t.enumerate() {
      line((x, 0.55), (x, -2.55), stroke: (paint: luma(150), dash: "dashed", thickness: 0.5pt))
      content((x, 0.8), text(size: 7.5pt, namen.at(i)))
    }
    let balken(y, von, bis, name, body, c) = {
      rect((von, y - 0.22), (bis, y + 0.22), fill: hell(c), stroke: 0.6pt + c, radius: 0.04)
      content(((von + bis) / 2, y), text(size: 7pt, body))
      content((3.6, y), anchor: "east", text(size: 7.5pt, name))
    }
    balken(0, 4.0, 10.25, [`incoming_call`], [Anfrage mit Zone, Kontext, Signal], farbe.server)
    balken(-0.7, 4.0, 10.0, [Eintrag in `incoming_`], [abbrechbar mit `remote.cancel`], farbe.sitzung)
    balken(-1.4, 4.0, 14.6, [Platz], [zählt in `in_flight_`], farbe.fehler)
    balken(-2.1, 10.0, 14.6, [Antwort], [in der Queue, trägt den Platz], farbe.transport)
  }),
  caption: [Was ein eingehender Aufruf wie lange belegt. Der Speicher der Anfrage wird mit dem Handler frei, der Platz erst, wenn die Antwort geschrieben ist.],
) <abb-platz>

== Gegendruck <kap-sitzung-gegendruck>

Ohne Grenze könnte die andere Seite beliebig viele Aufrufe schicken, und jeder kostete eine `incoming_call`, eine Coroutine und am Ende eine Antwort in der Queue. Eine Gegenseite, die ihre Antworten nicht liest, ließe diese Queue ohne Ende wachsen. Deshalb bearbeitet eine Sitzung höchstens `max_in_flight` Aufrufe der anderen Seite gleichzeitig, voreingestellt 1024. Eine Anfrage zählt, bis ihre Antwort geschrieben ist, eine Benachrichtigung, bis ihr Handler fertig ist, ein Stream, bis seine Antwort geschrieben ist.

#entscheidung(
  [Der Platz als Token in der Antwort],
  lage: [Ein Aufruf soll seinen Platz behalten, bis seine Antwort geschrieben ist; sonst könnte eine Gegenseite, die nicht liest, Antworten ohne Grenze auflaufen lassen. Der Speicher der Anfrage aber wird schon mit dem Handler nicht mehr gebraucht.],
  optionen: [(a) Die `incoming_call` bis zum Schreiben der Antwort am Leben halten. Dann belegte die Anfrage samt Zone und Kontext ihren Speicher länger als nötig. (b) Die Verbindung zählen lassen, welche Antworten geschrieben sind. Dann müsste sie Aufrufe kennen. (c) Den Platz als eigenes Objekt: ein `shared_ptr<void>`, dessen Deleter den Platz freigibt und den die Antwort als `keep_alive` mitnimmt.],
  wahl: [(c). Die Verbindung weiß nichts von Plätzen; sie gibt `keep_alive` frei, wenn die Nachricht geschrieben oder verworfen ist. Die Anfrage wird mit ihrem Handler frei, der Platz mit ihrer Antwort.],
  beleg: [#ort("src/session.cpp", "incoming_call::incoming_call("). Tests: „connections handle at most max_in_flight calls at a time“, „a peer that does not read its responses stops the connection from reading“.],
)

=== Pausieren

#auszug("src/session.cpp", "bool session::must_pause_reading() const noexcept {", zeilen: 9)

Am Limit hört der Leser auf zu lesen. Dann liest auch niemand mehr aus dem Bytestrom: Bei TCP füllt sich der Empfangspuffer des Betriebssystems, das Empfangsfenster schließt sich, und die Gegenseite kann irgendwann nicht mehr schreiben. Bei einer Pipe ist es ihre Kapazität. Der Gegendruck reicht so bis zum Absender, ohne dass diese Seite etwas puffern muss. Der Test „a peer that does not read its responses stops the connection from reading“ zeigt das über eine Pipe von 64 KiB: Schon die erste Antwort ist doppelt so groß wie die Pipe und füllt sie, beide Plätze bleiben belegt, der Server liest nicht weiter, und erst als die Testseite die Antworten liest, geht es weiter, bis alle zehn Aufrufe bedient sind.

Geweckt wird der Leser an vier Stellen, und jedes Mal prüft er seine Bedingung neu: wenn ein Platz frei wird (`end_in_flight`), wenn diese Seite einen Aufruf oder Stream startet (`start_call`, `start_stream`), wenn ein Stream dieser Seite auf Kredit wartet (`await_credit`), und wenn die Sitzung geschlossen wird (`close`). Eine geschlossene Sitzung pausiert nie: Der Leser soll dann bis zur Prüfung auf `is_open()` durchlaufen und die Schleife beenden.

#figure(
  diagram(
    spacing: (9mm, 6mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), [vor dem nächsten `receive()`], shape: fletcher.shapes.pill, name: <s>, fill: hell(farbe.sitzung)),
    node((0, 1), align(center)[#klein[`in_flight_ ≥ max_in_flight_`?]], shape: fletcher.shapes.diamond, name: <limit>),
    node((0, 2.2), align(center)[#klein[wartet diese Seite auf \ Antworten oder Kredit?]], shape: fletcher.shapes.diamond, name: <warten>),
    node((0, 3.4), align(center)[pausieren: \ auf `read_gate_` warten], name: <pause>, fill: hell(farbe.fehler), width: 40mm),
    node((1.4, 1), [lesen], name: <lesen1>, fill: hell(farbe.server), width: 42mm),
    node((1.4, 2.2), align(center)[lesen; neue Anfragen ablehnen \ (`overloaded`), Benachrichtigungen \ verwerfen], name: <lesen2>, fill: hell(farbe.server), width: 48mm),
    node((1.4, 3.4), align(center)[#klein[Der Bytestrom füllt sich, \ die Gegenseite wird \ beim Schreiben gebremst.]], name: <tcp>, fill: hell(farbe.transport), width: 42mm),
    edge(<s>, <limit>, "-|>"),
    edge(<limit>, <lesen1>, "-|>", klein[nein]),
    edge(<limit>, <warten>, "-|>", klein[ja]),
    edge(<warten>, <lesen2>, "-|>", klein[ja]),
    edge(<warten>, <pause>, "-|>", klein[nein]),
    edge(<pause>, <tcp>, "--|>"),
    edge(<pause>, <limit>, "-|>", bend: 70deg, klein[geweckt]),
  ),
  caption: [Wie der Leser am Limit entscheidet. Er pausiert nur, wenn diese Seite auf nichts wartet, das nur er liefern kann.],
) <abb-gegendruck>

=== Warum der Leser manchmal weiterlesen muss

Der Leser pausiert nicht, solange diese Seite auf eigene Antworten wartet (`waiting_calls_`) oder ein Stream, den sie liefert, auf Kredit (`credit_waiters_`). Beides kann nur er empfangen. Wartet ein Stream nur darauf, dass seine Elemente geschrieben werden, pausiert der Leser trotzdem, denn dafür braucht es ihn nicht (@kap-streams-schreibfenster). Ein Handler, der die andere Seite zurückruft, bekäme sonst seine Antwort nie: Er hält einen Platz, sein Rückruf wartet auf eine Antwort, und die liegt ungelesen im Strom, weil der Leser am Limit pausiert. @abb-verklemmung zeigt den Test „calls beyond max_in_flight are refused while the connection waits for a response“ mit `max_in_flight = 1`.

#figure(
  sequenz(
    (([Client], farbe.client), ([Sitzung des Servers], farbe.sitzung), ([Handler `greet`], farbe.nutzer)),
    (
      (0, 1, [`greet()`]),
      (1, 1, [Platz 1 von 1], farbe.sitzung),
      (1, 2, [starten]),
      (2, 1, [`client_name()` über den Peer]),
      (1, 0, [`[0, 0, "client_name", []]`], farbe.protokoll),
      (1, 1, [wartet auf Antwort: liest weiter], farbe.sitzung),
      (0, 1, [Benachrichtigung `record(1)`]),
      (1, 1, [kein Platz: verworfen], farbe.fehler),
      (0, 1, [`record(2)`]),
      (1, 0, [`overloaded`], farbe.fehler),
      (0, 1, [`[1, 0, nil, "client"]`], farbe.protokoll),
      (1, 2, [Antwort für den Rückruf]),
      (2, 1, [`"hello client"`]),
      (1, 0, [Antwort auf `greet`], farbe.protokoll),
      (1, 1, [geschrieben: Platz frei], farbe.sitzung),
    ),
    breite: 5.2,
    abstand: 0.62,
  ),
  caption: [Ein Rückruf bei `max_in_flight = 1`. Würde der Leser beim Rückruf pausieren, bliebe die Antwort des Clients ungelesen, und `greet` behielte seinen Platz für immer. Weil er weiterliest, findet `record(2)` keinen Platz und wird abgelehnt.],
) <abb-verklemmung>

Liest der Leser am Limit weiter, kommen auch neue Aufrufe der anderen Seite an, für die kein Platz frei ist. Sie werden abgelehnt:

#auszug("src/session.cpp", "void session::refuse(std::uint32_t msgid) {", zeilen: 13)

Eine Anfrage bekommt eine Fehlerantwort mit `overloaded`, beim Auslaufen mit `shutting_down`, nur einen Kopf ohne Nutzlast. Wie viele solche Antworten noch ungeschrieben sein dürfen, prüft `refuse` vorher (@kap-sitzung-ablehnungen). Eine Benachrichtigung hat keine Antwort, mit der sie sich ablehnen ließe; sie wird verworfen. Die Benachrichtigungen von `remote` selbst werden immer behandelt, auch am Limit: Ein `remote.cancel` kann einen Platz freimachen, und `remote.credit` und `remote.item` gehören zu Streams, die ihren Platz schon haben (Test „streams go on while the other side is at its limit of calls“).

#entscheidung(
  [Ablehnen statt Einreihen am Limit],
  lage: [Am Limit muss der Leser weiterlesen, solange diese Seite auf Antworten wartet. Dabei kommen Aufrufe der anderen Seite an, für die kein Platz frei ist.],
  optionen: [(a) Sie einreihen, bis ein Platz frei wird. Der Speicher wäre dann nicht mehr begrenzt, und ein verschachtelter Rückruf in eine Seite am Limit wartete auf einen Platz, den sein eigener Aufrufer hält. (b) Den Leser trotzdem anhalten: die Verklemmung aus @abb-verklemmung. (c) Ablehnen.],
  wahl: [(c). `overloaded` erfüllt die Bedingungen `retryable` und `not_executed` (@kap-fehler-bedingungen): Der Aufrufer weiß, dass nichts ausgeführt wurde, und kann den Aufruf gefahrlos wiederholen. Ein Client mit `max_attempts > 1` tut das selbst (@kap-client-wiederholen).],
  beleg: [#ort("src/session.cpp", "void session::dispatch(msgpack::object_handle handle) {"). Test: „calls beyond max_in_flight are refused while the connection waits for a response“.],
)

=== Ablehnungen mit Budget <kap-sitzung-ablehnungen>

Auch Ablehnungen kosten Speicher: Jede steht in der Queue der Verbindung, bis sie geschrieben ist, und belegt keinen Platz. Wartet diese Seite auf eine Antwort, die nie kommt, oder liefert sie einen Stream, dessen Leser keinen Kredit nachgibt, liest sie weiter. Wie viele Ablehnungen dann auflaufen, bestimmt eine Gegenseite, die Anfragen schickt, aber nichts liest. Im ersten Fall endet das spätestens mit der Frist des eigenen Aufrufs (`call_timeout`): Dann zählt er nicht mehr zu `waiting_calls_`, und der Leser pausiert wieder. Im zweiten Fall hat es die Gegenseite allein in der Hand, denn sie ist der Leser des Streams und bestimmt, wann Kredit kommt. In 0.4.0 konnte so jeder Client einen Server, der Stream-Prozeduren anbietet, zum Puffern ohne Grenze bringen (F34).

Seither zählt `refuse` die Ablehnungen, die noch in der Queue stehen, und schließt die Verbindung, bevor es mehr als `max_queued_refusals` werden, voreingestellt 65 536. Einen Zähler braucht es dafür nicht. Jede Ablehnung nimmt als `keep_alive` eine Kopie von `refusal_token_` mit, einem `shared_ptr`, den die Sitzung beim Anlegen erzeugt. Die Verbindung gibt `keep_alive` frei, sobald die Nachricht geschrieben oder verworfen ist, wie den Platz einer Antwort (@kap-verbindung-senden). Die Kopien neben der der Sitzung sind also genau die Ablehnungen in der Queue: `use_count() - 1`. Zählte die Sitzung selbst, müsste die Verbindung ihr das Schreiben jeder Ablehnung melden. Mit demselben Muster zählt ein Stream seine ungeschriebenen Elemente (@kap-streams-schreibfenster).

Ist das Budget erschöpft, wirft `refuse` eine `system_error` mit `too_many_refusals`. Sie verlässt `dispatch` und beendet die Leseschleife, die die Verbindung schließt und die Aufrufe dieser Seite mit diesem Code scheitern lässt (@kap-sitzung-ende). Die Gegenseite erfährt den Grund nicht. Ihn ihr zu schicken hätte keinen Sinn, denn sie liest ja nicht: Ihre Verbindung schließt sich, und ihre Aufrufe scheitern mit einem Transportfehler wie `eof`. Die Voreinstellung lässt Raum für die Ablehnungen mehrerer Lesevorgänge. Eine Gegenseite, die ihre Ablehnungen liest, erreicht die Grenze nicht; der Test „refusals that the other side reads do not add up“ zeigt das sogar mit einem Budget von 1.

#entscheidung(
  [Zu viele Ablehnungen schließen die Verbindung],
  lage: [Am Limit liest diese Seite weiter, solange nur der Leser liefern kann, worauf sie wartet, und jede neue Anfrage wird zu einer Ablehnung in der Queue. Wie viele es werden, bestimmt eine Gegenseite, die nichts liest.],
  optionen: [(a) Am Ende des Budgets doch das Lesen anhalten. Dann käme die Verklemmung aus @abb-verklemmung zurück, denn der Leser liest ja gerade, weil nur er die erwartete Antwort oder den Kredit empfangen kann. (b) Weitere Anfragen ohne Antwort verwerfen. Ihre Aufrufer warteten dann bis zu ihrer Frist, ohne Frist für immer, und ihre Nachrichten-IDs blieben so lange belegt. (c) Die ganze Schreib-Queue der Verbindung begrenzen. Das träfe auch Antworten, die schon `max_in_flight` begrenzt, und eigene Aufrufe, und verlangte für jede Art von Nachricht eine eigene Regel, was an der Grenze geschieht. (d) Die Verbindung schließen.],
  wahl: [(d). Eine Gegenseite, die weiter Anfragen schickt, aber ihre Ablehnungen nicht liest, ist fehlerhaft oder feindlich; jede andere Wahl ließe sie diese Seite blockieren oder deren Aufrufer warten. Das Budget zählt nur, was die Gegenseite erzwingen kann, und kostet eine Seite, die liest, nichts. Eine Ablehnung belegt seit F35 nur noch rund 130 Bytes, das volle Budget also rund 8 MiB.],
  beleg: [#ort("src/session.cpp", "void session::refuse(std::uint32_t msgid) {"), #ort("include/remote/options.h", "std::size_t max_queued_refusals = 65536;"). Tests: „a peer that does not read its refusals is disconnected“, „a peer that withholds room and reads no refusals is disconnected“, „refusals that the other side reads do not add up“.],
)

== Abbruch über die Leitung <kap-sitzung-abbruch>

Gibt ein Aufrufer auf, soll der Handler auf der anderen Seite nicht weiterlaufen, für ein Ergebnis, das niemand mehr will. Aufgeben kann ein Aufruf auf zwei Wegen (@kap-client-op): Seine Operation wird abgebrochen, terminal oder partiell (einen totalen Abbruch übergeht er, denn nach dem Senden kann er nicht mehr versprechen, dass nichts geschah), oder seine Frist läuft ab. In beiden Fällen ruft `end_wait` die Methode `abandon_call`, die den Aufruf austrägt und `remote.cancel` mit seiner ID schickt. Der Aufrufer scheitert sofort, mit `operation_aborted` oder `timed_out`; auf die Antwort wartet er nicht mehr.

#auszug("src/session.cpp", "void session::on_cancel(const msgpack::object &params) {")

#auszug("src/session.cpp", "void incoming_call::cancel() {")

Auf der anderen Seite findet `on_cancel` die Anfrage in `incoming_` und ruft `cancel()`. Das setzt `cancelled` und löst das Signal aus, dessen Slot an die Coroutine `serve_request` gebunden ist. Die Operation, auf die der Handler gerade wartet, endet mit `operation_aborted`, und weil die Coroutine sich den Abbruch merkt, auch die nächste, die er beginnt. Ein synchroner Handler lässt sich nicht unterbrechen; er kann `context::cancelled()` abfragen und früher aufhören. `cancelled` ist atomar, denn ein synchroner Handler mit eigenem Executor liest es von einem anderen Thread (@kap-server-executor). Ist die Anfrage schon beantwortet, steht sie nicht mehr in `incoming_`, und `remote.cancel` bewirkt nichts. Ein kaputtes `remote.cancel` wird übergangen (Test „malformed cancellations are ignored“).

#figure(
  sequenz(
    (([Aufrufer], farbe.client), ([Sitzung A], farbe.sitzung), ([Sitzung B], farbe.sitzung), ([Handler], farbe.nutzer)),
    (
      (0, 0, [Abbruch oder Frist], farbe.fehler),
      (0, 1, [`abandon_call`]),
      (1, 1, [`calls_[7]` = `nullptr`], farbe.sitzung),
      (0, 0, [scheitert sofort], farbe.fehler),
      (1, 2, [`remote.cancel [7]`], farbe.protokoll),
      (2, 2, [`incoming_[7]`: `cancel()`], farbe.sitzung),
      (2, 3, [terminal über den Slot]),
      (3, 3, [`operation_aborted`], farbe.fehler),
      (3, 2, [Ausnahme]),
      (2, 1, [`[1, 7, Fehler, nil]`], farbe.protokoll),
      (1, 1, [verworfen, 7 frei], farbe.sitzung),
    ),
    breite: 3.9,
    abstand: 0.62,
  ),
  caption: [Ein Abbruch zwischen zwei Sitzungen. Der Aufrufer scheitert sofort; der Handler auf der anderen Seite endet mit `operation_aborted`, und seine Antwort gibt die ID 7 frei.],
) <abb-abbruch>

Der abgebrochene Handler endet meist mit einer Ausnahme, und `serve_request` schickt eine Fehlerantwort. Niemand liest sie, aber sie gibt die ID beim Aufrufer frei. Abbruch und Antwort brauchen deshalb keine weitere Abmachung zwischen den Seiten.

#entscheidung(
  [Abbruch per Benachrichtigung],
  lage: [msgpack-rpc kennt keinen Abbruch. Ohne ihn läuft der Handler eines aufgegebenen Aufrufs zu Ende und belegt Zeit, Speicher und einen Platz.],
  optionen: [(a) Nichts tun. (b) Ein neuer Nachrichtentyp. Andere Implementierungen hielten ihn für einen Protokollfehler. (c) Eine Benachrichtigung mit einem reservierten Namen, `remote.cancel`, und der ID als Parameter.],
  wahl: [(c). Eine Benachrichtigung ist gültiges msgpack-rpc. Eine andere Implementierung verwirft sie als Benachrichtigung einer Prozedur, die sie nicht kennt, und der Handler läuft dort eben zu Ende (@kap-protokoll-erweiterungen).],
  beleg: [#ort("src/session.cpp", "void session::abandon_call(pending_call &call) noexcept {"), #ort("src/session.cpp", "void session::on_cancel(const msgpack::object &params) {"). Tests: „cancelling a call cancels its handler on the other side“, „calls that time out cancel their handler“, „calls support partial cancellation“, „calls ignore total cancellation“, „cancellations are notifications that carry the msgid“.],
)

Auch ohne `remote.cancel` werden Handler abgebrochen: wenn ihre Verbindung endet, denn ihre Antworten empfinge niemand mehr (@kap-sitzung-ende, Test „handlers are cancelled when their connection is lost“). Benachrichtigungen werden nie abgebrochen; sie stehen nicht in `incoming_`.

== Auslaufen <kap-sitzung-auslaufen>

`server::async_stop` lässt jede Sitzung auslaufen: Sie nimmt keine neuen Aufrufe mehr an, bearbeitet die laufenden zu Ende, schreibt die Antworten und schließt dann (@kap-server-stopp). Der Server ruft dazu `drain()` auf dem Strand jeder Sitzung (#ort("src/server.cpp", "boost::asio::dispatch(s->get_executor(), [s] { s->drain(); });")):

#auszug("src/session.cpp", "void session::drain() {", zeilen: 16)

Ab `drain()` findet kein Aufruf mehr einen Platz: `dispatch` lehnt jede Anfrage mit `shutting_down` ab und verwirft jede Benachrichtigung außer denen von `remote` selbst, als wäre die Sitzung am Limit. `shutting_down` erfüllt wie `overloaded` die Bedingungen `retryable` und `not_executed`; der Aufrufer weiß, dass nichts ausgeführt wurde. `watch_drain` wartet auf `drained_`, bis kein Aufruf mehr in Bearbeitung ist. Weil ein Platz erst mit dem Schreiben seiner Antwort frei wird, sind dann alle Antworten draußen. In der Queue können nur noch Ablehnungen stehen, und `close_when_written()` schließt erst, wenn auch sie geschrieben sind (@kap-verbindung). Wird die Sitzung vorher geschlossen, weckt `close()` den Beobachter, und der hört auf zu warten.

#figure(
  sequenz(
    (([Server], farbe.server), ([Sitzung], farbe.sitzung), ([Client], farbe.client)),
    (
      (none, none, [`delay(100)` läuft und belegt einen Platz]),
      (0, 1, [`async_stop`: `drain()`]),
      (1, 1, [`draining_`, `watch_drain`], farbe.sitzung),
      (2, 1, [`ping()`]),
      (1, 2, [`shutting_down`], farbe.fehler),
      (1, 1, [Handler fertig], farbe.sitzung),
      (1, 2, [`[1, 0, nil, 100]`], farbe.protokoll),
      (1, 1, [geschrieben: `in_flight_ = 0`], farbe.sitzung),
      (1, 1, [`close_when_written()`], farbe.sitzung),
      (1, 2, [Verbindung zu], farbe.transport),
      (1, 0, [`run` endet]),
      (0, 0, [letzte Sitzung: Stopp fertig], farbe.server),
    ),
    breite: 5.0,
    abstand: 0.62,
  ),
  caption: [Eine Sitzung läuft aus, wie im Test „calls that arrive while a server stops are refused“. Der laufende Aufruf wird fertig, der neue abgelehnt; geschlossen wird erst, wenn alles geschrieben ist.],
) <abb-auslaufen>

#entscheidung(
  [Auslaufen mit den Teilen des Gegendrucks],
  lage: [Ein Server soll stoppen können, ohne laufende Aufrufe abzuschneiden: neue ablehnen, laufende beenden, ihre Antworten schreiben, dann schließen.],
  optionen: [(a) Eine eigene Buchführung über laufende Aufrufe und ungeschriebene Antworten. (b) Die Teile des Gegendrucks wiederverwenden: Plätze, die erst mit der geschriebenen Antwort frei werden, das Ablehnen und einen Timer als Signal.],
  wahl: [(b). Auslaufen heißt: Kein Aufruf findet mehr einen Platz. Sind keine Plätze mehr belegt, ist jede Antwort geschrieben. `close_when_written()` sorgt dafür, dass auch die letzten Ablehnungen ankommen.],
  beleg: [#ort("src/session.cpp", "boost::asio::awaitable<void> session::watch_drain(std::shared_ptr<session> self) {"). Tests: „stopping a server gracefully lets the calls in flight finish“, „calls that arrive while a server stops are refused“, „cancelling a graceful stop closes the connections right away“, „servers without connections stop gracefully right away“.],
)

== Das Ende einer Verbindung <kap-sitzung-ende>

Wie auch immer die Leseschleife endet, danach schließt `run` die Verbindung, lässt die wartenden Aufrufe scheitern und bricht die laufenden Handler ab:

#auszug("src/session.cpp", "void session::fail_pending_calls(const boost::system::error_code &reason) {", zeilen: 20)

Ist die Verbindung zu, kommt keine Antwort mehr, und jede ID ist frei. `fail_pending_calls` verschiebt die Tabelle deshalb zuerst in eine lokale Variable und arbeitet diese ab. Jeder wartende Aufruf scheitert mit dem Grund, aus dem die Verbindung endete. Streams bleiben am Leben, bis die lokale Tabelle zerstört wird, nachdem jeder sein Ende gesehen hat. Auch `cancel_incoming_calls` läuft über eine Tabelle, die sich dabei nicht ändern darf; hier genügt, dass `cancel()` keinen Handler sofort fortsetzt (@kap-nebenlaeufigkeit-fail).

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Grund][Wann],
    [`eof`], [Die andere Seite hat die Verbindung geschlossen.],
    [`connection_reset`, `broken_pipe` …], [Die Verbindung ist abgerissen, bemerkt beim Lesen oder beim Schreiben. Ein gescheiterter Schreibvorgang gibt seinen eigenen Fehler weiter (@kap-fehler-verbindung).],
    [`operation_aborted`], [Diese Seite hat geschlossen: `close()` der Sitzung, etwa durch `client::close`, `server::stop` oder eine neue Verbindung des Clients, oder eine auslaufende Sitzung ist fertig.],
    [`message_too_large`], [Eine Nachricht überschritt `max_message_size` oder `max_elements` (@kap-verbindung-grenzen).],
    [`protocol_error`], [Die Bytes waren kein msgpack oder kein msgpack-rpc.],
    [`too_many_refusals`], [Die andere Seite schickte Anfragen und las ihre Ablehnungen nicht (@kap-sitzung-ablehnungen).],
    [`not_enough_memory`, `io_error`], [Dieser Seite ging der Speicher aus, oder ihr Strom warf eine Ausnahme, die keine `system_error` ist (`error_code_for`).],
  ),
  caption: [Die Gründe, die `run` zurückgibt. Wartende Aufrufe dieser Seite scheitern mit genau diesem Code.],
) <tab-sitzung-ende>

Den Grund bekommen die wartenden Aufrufe als `system_error`; der Completion Handler von `run` erhält ihn auch, wertet ihn aber weder beim Client noch beim Server aus. Der Client trägt die Sitzung aus und verbindet sich neu, wenn er das soll (@kap-client-wiederverbinden). Der Server trägt sie aus `sessions_` aus; war es die letzte und läuft ein `async_stop`, ist der Stopp damit fertig (@kap-server-stopp). Ein Peer, der die Sitzung schwach hält, findet sie danach geschlossen oder zerstört, und Aufrufe über ihn scheitern mit `not_connected` (@kap-peer-lebensdauer, Test „calls through a peer fail once its connection is closed“).

#auszug("src/session.cpp", "void session::close() {")

`close()` ist der Weg von außen: Es schließt die Verbindung, und das laufende Lesen endet mit `operation_aborted`. Es weckt auch einen pausierten Leser und einen wartenden Beobachter des Auslaufens, denn die warten nicht auf die Verbindung, sondern auf ihre Timer (Tests „closing the client fails pending calls“, „stopping the server fails pending calls“).

== Streams in der Sitzung <kap-sitzung-streams>

Streams nutzen dieselben Tabellen und dieselbe Leseschleife wie Aufrufe; @kap-streams erklärt sie ganz. Für die Sitzung sind es fünf Methoden:

- `start_stream` trägt den Stream wie einen Aufruf ein und schickt mit der Anfrage gleich Kredit für `stream_window` Elemente, im selben Puffer, damit beides hinausgeht oder keines (#ort("src/session.cpp", "void session::start_stream(")).
- `on_item` legt ein Element in den Puffer des lesenden Streams. Kommen mehr Elemente als Kredit, scheitert der Stream mit `protocol_error`, und die andere Seite bekommt `remote.cancel` (#ort("src/session.cpp", "void session::on_item(")).
- `grant_credit` gewährt neuen Kredit, sobald der Leser ein halbes Fenster genommen hat (#ort("src/session.cpp", "void session::grant_credit(pending_call &call) noexcept {"), @kap-streams-kredit).
- `on_credit` addiert gewährten Kredit, ohne überzulaufen, und weckt einen Stream, der darauf wartet (#ort("src/session.cpp", "void session::on_credit(")).
- `await_credit` lässt einen Stream, den diese Seite liefert, auf Kredit oder auf das Schreiben seiner Elemente warten. Fehlt ihm Kredit, zählt es ihn in `credit_waiters_`, damit der Leser nicht pausiert (#ort("src/session.cpp", "boost::asio::awaitable<void> session::await_credit(")).

#fragen(
  [Wodurch unterscheiden sich Client und Server noch, wenn beide dieselbe Sitzung verwenden, und warum können beide gleichzeitig Aufrufe mit der ID 0 haben?],
  [Warum bleibt die ID eines aufgegebenen Aufrufs belegt, und wann wird sie frei?],
  [Wann zählt ein eingehender Aufruf zu den Aufrufen in Bearbeitung, und warum bis zum Schreiben seiner Antwort und nicht nur bis zum Ende seines Handlers?],
  [Warum darf der Leser nicht pausieren, solange diese Seite auf eigene Antworten wartet, und was geschieht dann mit Aufrufen über dem Limit?],
  [Warum lehnt die Sitzung Aufrufe am Limit ab, statt sie einzureihen, und was kann der Aufrufer mit `overloaded` anfangen?],
  [Wie erreicht ein Abbruch den Handler auf der anderen Seite, und warum ist `remote.cancel` eine Benachrichtigung?],
  [Warum beantwortet die Sitzung auch abgebrochene Anfragen?],
  [Woran erkennt eine auslaufende Sitzung, dass alle Antworten geschrieben sind, und warum schließt sie mit `close_when_written()`?],
)
