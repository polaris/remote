#import "../../vorlage.typ": *

= Der Server <kap-server>

Der Server nimmt Verbindungen an, liest Anfragen, ruft die registrierten Handler auf und schickt ihre Ergebnisse zurück. Sein Code hat zwei Hälften. In `server.h` steht die Typmaschinerie, die einen Handler beliebigen Typs in eine einheitliche Funktion verpackt. In `server.cpp` steht der typfreie Rest: Annahme, Leseschleife, Ausführen der Anfragen, Stoppen.

== Der Zustand

#auszug("src/server.cpp", "    const boost::asio::any_io_executor executor_;", bis: "    std::unordered_map<const connection *, std::weak_ptr<connection>> connections_;")

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Mitglied][Inhalt][Geschützt durch],
    [`executor_`], [Executor des Nutzers. Daraus entsteht für jede Verbindung ein neuer Strand.], [unveränderlich],
    [`acceptor_`], [Der lauschende Socket, auf einem eigenen Strand.], [Strand des Acceptors],
    [`started_`], [Ob `start()` schon lief.], [nur vor dem Start benutzt],
    [`handlers_`], [Name → `procedure_handler`.], [nach dem Start unveränderlich],
    [`stopped_`, `connections_`], [Ob `stop()` lief; alle offenen Verbindungen.], [`std::mutex`],
  ),
  caption: [Der Zustand von `server_impl`.],
)

Hier gibt es einen Mutex, beim Client nicht. `connections_` berühren drei Seiten: die Annahmeschleife auf dem Strand des Acceptors, jede Leseschleife auf dem Strand ihrer Verbindung, wenn sie endet, und `stop()` auf irgendeinem Thread. Ein einzelner Strand kann das nicht schützen, weil diese Stellen auf verschiedenen Strands laufen. Der Lock wird nur kurz gehalten und liegt nicht im Pfad einer Anfrage.

== Bauen und binden

#auszug("src/server.cpp", "    server_impl(const boost::asio::any_io_executor &executor, const boost::asio::ip::tcp::endpoint &endpoint,")

Der Konstruktor bindet sofort und lauscht. Fehler wie „Adresse belegt“ kommen damit als Ausnahme aus dem Konstruktor, nicht später aus einer Coroutine, wo sie niemand fangen würde. Port 0 wählt einen freien Port; `local_endpoint()` sagt, welchen. Die Tests nutzen das, damit sie nie um einen festen Port konkurrieren.

== Prozeduren registrieren: die Typlöschung <kap-server-typloeschung>

Die Tabelle `handlers_` muss Handler beliebiger Typen aufnehmen: Lambdas mit und ohne Captures, Funktionszeiger, Funktionsobjekte, synchron und asynchron, mit beliebigen Argument- und Rückgabetypen. Sie speichert deshalb einen einheitlichen Typ:

#auszug("include/remote/server.h", "/// Converts the params array of a request into the procedure's arguments, then returns an", bis: "        std::function<boost::asio::awaitable<msgpack::sbuffer>(const msgpack::object &params)>;")

Eine `procedure_handler` nimmt das Array der Parameter als msgpack-Objekt und liefert ein Awaitable mit dem serialisierten Ergebnis. Für den Rest des Servers sehen alle Handler gleich aus. `add_procedure` baut eine solche Funktion aus dem Handler des Nutzers:

#auszug("include/remote/server.h", "void server::add_procedure(", davor: 1, markiert: ("static_assert",))

#figure(
  diagram(
    spacing: (7mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[Handler des Nutzers \ #klein[`[](const std::string &s)` \ `{ return s; }`]], name: <h>, fill: hell(farbe.nutzer), width: 40mm),
    node((0, 1), align(center)[`shared_ptr<Handler>` \ #klein[kopierbar, auch wenn \ der Handler es nicht ist]], name: <sp>, fill: hell(farbe.api), width: 40mm),
    node((0, 2), align(center)[Lambda `[shared_handler]` \ #klein[`(const msgpack::object &params)`]], name: <l>, fill: hell(farbe.api), width: 40mm),
    node((0, 3), align(center)[`std::function` \ #klein[`procedure_handler`]], name: <f>, fill: hell(farbe.server), width: 40mm),
    node((2, 1), align(center)[`convert_arguments` \ #klein[params → `std::tuple<std::string>`, \ sonst `invalid_arguments`]], name: <ca>, fill: hell(farbe.protokoll), width: 44mm),
    node((2, 2), align(center)[`invoke<Result>` (Coroutine) \ #klein[Handler aufrufen, ggf. `co_await`, \ Ergebnis packen]], name: <inv>, fill: hell(farbe.protokoll), width: 44mm),
    node((2, 3), align(center)[`awaitable<sbuffer>`], name: <aw>, fill: hell(farbe.server), width: 44mm),
    edge(<h>, <sp>, "-|>", klein[`make_shared`], label-side: left),
    edge(<sp>, <l>, "-|>", klein[gefangen], label-side: left),
    edge(<l>, <f>, "-|>", klein[gespeichert in \ `handlers_`], label-side: left),
    edge(<l>, <ca>, "-|>", klein[1. sofort]),
    edge(<l>, <inv>, "-|>", klein[2.]),
    edge(<inv>, <aw>, "-|>"),
  ),
  caption: [Was `add_procedure` aus einem Handler macht. Beim Aufruf wandelt das Lambda zuerst die Argumente um und gibt dann die Coroutine `invoke` zurück.],
) <abb-typloeschung>

Die Teile im Einzelnen:

- *`std::decay_t<Args>`.* Die Signatur darf `const std::string &` enthalten. Gespeichert und umgewandelt wird aber in einen Wert, `std::string`; eine Referenz auf ein Element von `params` gibt es nicht. Das Tupel der Argumente ist deshalb `std::tuple<std::decay_t<Args>...>`.
- *Zwei `static_assert`.* Sie prüfen, ob sich der Handler mit diesen Werten aufrufen lässt und ob sein Ergebnis, bei asynchronen Handlern der Wert im Awaitable, in den Ergebnistyp der Prozedur umwandelbar ist. Ohne sie bekäme der Nutzer bei einem Fehler eine Seite Template-Meldungen aus dem Inneren von `std::apply`; mit ihnen eine Zeile.
- *`std::shared_ptr<Handler>`.* `std::function` verlangt ein kopierbares Funktionsobjekt. Ein Handler, der etwa einen `std::unique_ptr` fängt, ist es nicht. Im `shared_ptr` ist er es, und alle Kopien der `std::function` teilen sich denselben Handler.
- *Umwandeln vor dem Aufruf.* Das Lambda ruft `convert_arguments` sofort auf, nicht erst in der Coroutine. Ein Fehler kommt so als `invalid_arguments` heraus, bevor der Handler läuft, und nicht als Ausnahme aus dem Handler, die zu `procedure_failed` würde.

#auszug("include/remote/server.h", "Tuple convert_arguments(", davor: 1)

Die Zahl der Argumente wird eigens geprüft. msgpack würde ein Array mit zu vielen Elementen sonst stillschweigend in ein kürzeres Tupel umwandeln.

=== Vier Fälle in einer Coroutine

#auszug("include/remote/server.h", "template<typename Result, typename Handler, typename Tuple>")

`invoke` deckt mit `if constexpr` vier Fälle ab: Ergebnis `void` oder nicht, mal Handler synchron oder asynchron. Ob der Handler asynchron ist, erkennt das selbst geschriebene Merkmal `is_awaitable`, eine Spezialisierung auf `boost::asio::awaitable<T, Executor>`. Der verworfene Zweig eines `if constexpr` wird nicht instanziiert. Deshalb übersetzt `co_await` auf dem Ergebnis eines synchronen Handlers nie, und es muss auch nicht übersetzen.

Bei `void` packt `invoke` ein `nil` als Ergebnis. Die Antwort zeigt dem Client so, dass der Aufruf fertig ist.

`invoke` nimmt das Tupel per Wert. Damit liegen die Argumente im Frame der Coroutine. Ein asynchroner Handler mit einem Parameter `const std::string &` bindet seine Referenz an ein Element dieses Tupels, und das lebt, bis `invoke` fertig ist, also über jedes `co_await` im Handler hinweg.

#entscheidung(
  [Registrieren nur vor dem Start],
  lage: [Nach dem Start lesen die Anfragen aller Verbindungen `handlers_` gleichzeitig, auf verschiedenen Strands und womöglich verschiedenen Threads.],
  optionen: [(a) Die Tabelle mit einem Mutex oder `shared_mutex` schützen. Ein Lock in jeder Anfrage. (b) Registrieren nur vor dem Start; danach ist die Tabelle unveränderlich.],
  wahl: [(b). Lesen ohne Lock ist sicher, wenn niemand mehr schreibt und die Schreibvorgänge vor allen Lesevorgängen geschehen (happens-before). `start()` startet die Annahme mit `co_spawn`, und die Übergabe an den Executor stellt diese Ordnung her. `add_procedure` nach dem Start und eine doppelte Registrierung werfen `std::logic_error`.],
  beleg: [#ort("src/server.cpp", "    void add_handler(std::string_view name, procedure_handler &&handler) {"). Tests: „servers reject a procedure registered twice“, „servers reject procedures added after start“, „servers reject a second start“.],
)

== Verbindungen annehmen

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> accept(std::shared_ptr<server_impl> self) {")

- `async_accept(make_strand(executor_), …)` legt den neuen Socket gleich auf einen neuen Strand. Diese Überladung gibt dem Socket einen anderen Executor als dem Acceptor.
- `operation_aborted` heißt: `stop()` hat den Acceptor geschlossen. Die Schleife endet.
- Jeder andere Fehler ist meist ein Mangel an Dateideskriptoren (`EMFILE`). Die Schleife wartet dann 100 ms, statt in einer engen Schleife immer wieder zu scheitern, bis Verbindungen geschlossen werden.
- Unter dem Mutex prüft die Schleife `stopped_` und trägt die Verbindung ein. Die Prüfung schließt einen Wettlauf: Kommt eine Verbindung an, während `stop()` läuft, würde sie sonst nach dem Schließen aller Verbindungen eingetragen und bliebe offen.

== Die Leseschleife

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> serve(std::shared_ptr<server_impl> self, std::shared_ptr<connection> conn) {")

Für jede Anfrage startet die Schleife eine eigene Coroutine auf dem Strand der Verbindung und liest sofort weiter. Die Coroutine bekommt die Anfrage und das Handle der Nachricht; das Handle hält die Zone am Leben, in die `req.params` und `req.method` zeigen.

Endet die Schleife, aus welchem Grund auch immer, schließt sie die Verbindung und trägt sie aus. Ein Formatfehler, eine verletzte Grenze und ein Abbruch durch die Gegenstelle enden alle hier. Andere Verbindungen merken davon nichts.

#entscheidung(
  [Eine Coroutine je Anfrage],
  lage: [Ein asynchroner Handler kann lange warten, etwa auf eine Datenbank. Anfragen dahinter sollen nicht warten müssen.],
  optionen: [(a) Die Leseschleife wartet selbst auf jeden Handler. Dann laufen die Anfragen einer Verbindung nacheinander, und eine langsame hält alle auf (Head-of-Line-Blocking). (b) Eine eigene Coroutine je Anfrage.],
  wahl: [(b). Anfragen einer Verbindung laufen nebenläufig auf ihrem Strand, also verschränkt, aber nicht parallel. Antworten gehen hinaus, sobald ihr Handler fertig ist, in beliebiger Reihenfolge. Das erlaubt Pipelining.],
  beleg: [Test „responses of asynchronous handlers arrive as they complete“.],
)

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let zeilen = (
      ([Anfrage A: `delay(300)`], 0.0, 3.0, farbe.server),
      ([Anfrage B: `delay(100)`], 0.2, 1.2, farbe.server),
      ([Anfrage C: `add(1, 2)`], 0.4, 0.5, farbe.server),
    )
    for (i, (name, a, b, c)) in zeilen.enumerate() {
      let y = -i * 0.75
      content((-0.2, y), anchor: "east", text(size: 8pt, name))
      rect((a * 2, y - 0.22), (b * 2, y + 0.22), fill: hell(c), stroke: 0.6pt + c, radius: 0.05)
      line((b * 2, y), (b * 2, -2.6), stroke: (paint: c, dash: "dotted", thickness: 0.5pt))
    }
    line((0, -2.6), (6.6, -2.6), mark: (end: ">", fill: black), stroke: 0.5pt)
    content((6.6, -2.9), anchor: "east", text(size: 7.5pt)[Zeit in 100 ms])
    content((1.0, -2.3), text(size: 7.5pt)[C])
    content((2.4, -2.3), text(size: 7.5pt)[B])
    content((6.0, -2.3), text(size: 7.5pt)[A])
    content((3.3, -1.95), text(size: 7.5pt, fill: luma(80))[Reihenfolge der Antworten:])
  }),
  caption: [Drei Anfragen auf einer Verbindung, in der Reihenfolge A, B, C gesendet. Die Antworten gehen in der Reihenfolge C, B, A hinaus. Die msgid ordnet sie beim Client zu.],
) <abb-reihenfolge>

== Eine Anfrage ausführen <kap-server-anfrage>

#auszug("src/server.cpp", "    // `handle` owns the memory that `req.params` refers to; it is passed in to keep it alive.", bis: "        conn->send(std::move(response));")

#figure(
  table(
    columns: (1fr, auto, 1.3fr),
    table.header[Was passiert][Wo][Antwort],
    [Kein Handler unter diesem Namen], [Suche in `handlers_`], [`unknown_procedure`, „unknown procedure 'foo'“],
    [Parameter passen nicht: falsche Zahl oder falscher Typ], [`convert_arguments`, vor dem Handler], [`invalid_arguments`, „expected 2 argument(s)“ oder „argument type mismatch“],
    [Der Handler wirft eine `std::exception`], [`co_await` auf `invoke`], [`procedure_failed` mit `what()`],
    [Der Handler wirft etwas anderes], [ebenda], [`procedure_failed`, „unknown exception“],
    [Erfolg], [], [`[1, msgid, nil, result]`],
  ),
  caption: [Was eine Anfrage als Antwort bekommt.],
)

Das Senden ist sicher, obwohl viele Anfragen derselben Verbindung senden: Alle laufen auf dem Strand der Verbindung, und die Schreib-Queue ordnet die Nachrichten (@kap-verbindung-senden).

Ein synchroner Handler läuft ebenfalls auf diesem Strand. Rechnet er lange, hält er die Leseschleife seiner Verbindung auf und belegt einen Thread des `io_context`. Wer teure Arbeit hat, gibt sie in einem asynchronen Handler an einen eigenen Thread-Pool ab (@kap-ausblick).

== Benachrichtigungen

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> handle_notification(")

Eine Benachrichtigung ruft denselben Handler auf, aber niemand erfährt das Ergebnis. Unbekannte Namen, falsche Argumente und Ausnahmen werden stillschweigend verworfen, denn es gibt niemanden, dem man sie melden könnte.

== Stoppen

#auszug("src/server.cpp", "    void stop() {")

`stop()` darf von jedem Thread aus aufgerufen werden. Es schließt den Acceptor auf dessen Strand, setzt unter dem Mutex `stopped_` und schließt jede noch lebende Verbindung auf ihrem eigenen Strand. Jede Leseschleife endet dann mit `operation_aborted` und trägt sich aus. Die Clients sehen das Schließen, und ihre wartenden Aufrufe scheitern mit einem Transportfehler. Der Destruktor von `server` ruft `stop()` auf.

`stop()` wartet nicht, bis alle Handler fertig sind. Laufende Coroutinen laufen zu Ende, ihre Antworten verwirft die geschlossene Verbindung. Ein geordnetes Herunterfahren, das laufende Anfragen noch beantwortet, steht in @kap-ausblick.

#figure(
  sequenz(
    (([Client], farbe.client), ([Leseschleife], farbe.server), ([`handle_request` A], farbe.server), ([`handle_request` B], farbe.server), ([Handler], farbe.nutzer)),
    (
      (0, 1, [Anfrage A (msgid 1)]),
      (1, 2, [`co_spawn`]),
      (0, 1, [Anfrage B (msgid 2)]),
      (1, 3, [`co_spawn`]),
      (2, 4, [A: `delay(300)`, wartet]),
      (3, 4, [B: `add(1, 2)`]),
      (4, 3, [3]),
      (3, 0, [`[1, 2, nil, 3]`]),
      (none, none, [300 ms später]),
      (4, 2, [300]),
      (2, 0, [`[1, 1, nil, 300]`]),
    ),
    breite: 3.0,
  ),
  caption: [Zwei Anfragen auf einer Verbindung. B wird vor A beantwortet, obwohl A zuerst kam.],
) <abb-server-sequenz>

#fragen(
  [Warum braucht der Server einen Mutex, der Client aber nicht?],
  [Warum bindet der Konstruktor sofort, statt erst in `start()`?],
  [Wozu dient `std::decay_t<Args>` in `add_procedure`?],
  [Warum wird der Handler in einen `std::shared_ptr` gelegt?],
  [Warum werden die Argumente vor dem Aufruf des Handlers umgewandelt, und was wäre sonst anders?],
  [Welche vier Fälle deckt `invoke` ab, und warum übersetzt der Zweig mit `co_await` bei einem synchronen Handler nie?],
  [Warum darf `handlers_` ohne Lock gelesen werden?],
  [Welchen Wettlauf schließt die Prüfung von `stopped_` in der Annahmeschleife?],
  [Warum startet der Server für jede Anfrage eine eigene Coroutine?],
)
