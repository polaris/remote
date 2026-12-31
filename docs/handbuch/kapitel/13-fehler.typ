#import "../../vorlage.typ": *
#show figure.where(kind: table): set block(breakable: true)

= Fehler <kap-fehler>

Ein entfernter Aufruf kann auf mehr Arten scheitern als ein lokaler: Die Verbindung fehlt oder bricht ab, die Gegenseite schickt Unsinn, sie kennt die Prozedur nicht, der Handler wirft, die Antwort kommt nicht rechtzeitig, oder die Gegenseite hat gerade keinen Platz. `remote` meldet all das auf eine Weise: als `boost::system::system_error` mit einem Fehlercode, verpackt in einen `std::exception_ptr`. Seit 0.4.0 sind beide Enden einer Verbindung Sitzungen (@kap-sitzung). Fast alles in diesem Kapitel gilt deshalb für Aufrufe in beide Richtungen, für den Aufruf eines Clients ebenso wie für den Rückruf eines Servers über einen Peer.

Das Kapitel zeigt die Codes, die beiden Bedingungen, die sie nach der richtigen Reaktion ordnen, wo jeder Code entsteht, wie er zum Aufrufer gelangt und wo `remote` Fehler absichtlich verschluckt.

== Die Fehlercodes

#auszug("include/remote/error.h", "/// Errors reported by remote.", bis: "};")

Drei Teile machen aus der Aufzählung einen vollwertigen Fehlercode von `boost::system`. Dieselben drei Teile machen aus `remote::condition` eine Fehlerbedingung (@kap-fehler-bedingungen):

#auszug("include/remote/error.h", "const boost::system::error_category &error_category() noexcept;", bis: "struct boost::system::is_error_condition_enum<remote::condition> : std::true_type {};")

- *Eine Kategorie.* `error_category()` liefert ein Objekt einer Klasse, die von `boost::system::error_category` erbt. Sie gibt den Codes einen Namen („remote“) und Texte („timed out“, „overloaded“ …). Das Objekt ist statisch und lokal in der Funktion; seine erste Initialisierung macht C++ threadsicher:
  #auszug("src/error.cpp", "const boost::system::error_category &error_category() noexcept {", zeilen: 4)
- *`make_error_code(error)` im Namensraum `remote`.* `boost::system` findet die Funktion über argumentabhängige Suche (ADL), wenn es einen `remote::error` in einen `error_code` umwandeln soll.
- *Die Spezialisierung `is_error_code_enum<remote::error>`.* Sie erlaubt die implizite Umwandlung. Erst dadurch übersetzen `throw system_error{error::timed_out}` und `ec == remote::error::timed_out`.

Ein Code ist also ein Paar aus Zahl und Kategorie. Zwei Codes sind gleich, wenn beides übereinstimmt: Die 8 der Kategorie „remote“ ist ein anderer Code als eine 8 des Betriebssystems.

Die Werte von `unknown_procedure` (4), `invalid_arguments` (5), `procedure_failed` (6), `overloaded` (10) und `shutting_down` (11) gehören zum Format auf der Leitung: Sie stehen im Fehlerobjekt `[code, text]` einer Antwort (@kap-protokoll-fehler). Die übrigen verlassen den Prozess nie. Auch sie sollten sich nicht ändern, weil Nutzer sie speichern oder vergleichen könnten. `msgid_in_use` (9) wird seit 0.4.0 nicht mehr gemeldet, denn ein Aufruf überspringt Nachrichten-IDs, die noch belegt sind (@kap-sitzung-ausgehend). Der Enumerator bleibt stehen, sodass Code, der ihn nennt, weiter übersetzt; zu einer Bedingung gehört er seit F39 nicht mehr.

=== Fehler als Text

Seit 0.4.0 lassen sich Codes und Bedingungen direkt mit `std::format` ausgeben:

#auszug("include/remote/error.h", "/// Formats an error as its message, for example", bis: "};")

Der Formatter erbt von `std::formatter<std::string_view>` und damit auch dessen `parse()`: Es gilt die Formatangabe eines Strings, mit Breite, Füllzeichen und Ausrichtung. `format()` holt nur den Text über die Kategorie und reicht ihn an die Basisklasse weiter. Der Text ist ein temporärer `std::string`; die Basisklasse schreibt ihn in die Ausgabe, bevor er stirbt.

```cpp
std::format("{}", remote::error::timed_out);          // "timed out"
std::format("[{:>12}]", remote::error::timed_out);    // "[   timed out]"
std::format("{}", remote::condition::not_executed);   // "not executed"
```

Die Beispiele stammen aus dem Test „errors and conditions can be formatted“. Für `remote::condition` gibt es denselben Formatter. Die Technik dahinter beschreibt @kap-techniken.

== Wo welcher Fehler entsteht

#figure(
  table(
    columns: (auto, 1.25fr, 1fr),
    table.header[Code][Entsteht][Trifft],
    [`not_connected`], [diese Seite, bevor etwas gesendet ist: keine Sitzung (`call_state::send`, `stream_state::begin`), Sitzung schon geschlossen (`session::start_call`); ein Peer ohne Verbindung; ein Client, der gerade neu verbindet], [einen Aufruf; beim Stream das erste `async_next`],
    [`protocol_error`], [`receive()`: kein gültiges msgpack; `parse_message`: kein msgpack-rpc], [alle wartenden Aufrufe der Verbindung],
    [], [`on_item`: mehr Elemente als Kredit], [nur diesen Stream],
    [`message_too_large`], [`receive()`: `max_message_size` oder `max_elements` überschritten (@kap-verbindung-grenzen)], [alle wartenden Aufrufe auf der Seite, die zu viel empfängt],
    [`unknown_procedure`], [Gegenseite, `serve_request`: Name nicht in der Handler-Tabelle, auch auf einem Client], [einen Aufruf, über die Leitung],
    [`invalid_arguments`], [Gegenseite, `convert_arguments`: falsche Zahl oder falscher Typ], [einen Aufruf, über die Leitung],
    [`procedure_failed`], [Gegenseite: Handler oder Generator warf; diese Seite: fremdes Fehlerobjekt (`make_exception`)], [einen Aufruf oder Stream, über die Leitung],
    [`invalid_result`], [diese Seite, `convert_value`: Ergebnis oder Element passt nicht zum deklarierten Typ], [einen Aufruf; ein `async_next`],
    [`timed_out`], [diese Seite: keine Antwort, wenn der Timer abläuft (`call_state::end_wait`); kein Element (`stream_state::time_out`)], [einen Aufruf; einen Stream],
    [`msgid_in_use`], [nirgends mehr], [–],
    [`overloaded`], [Gegenseite, `session::refuse`: kein Platz frei, während sie selbst auf Antworten oder Kredit wartet], [einen Aufruf, über die Leitung],
    [`shutting_down`], [Gegenseite, `session::refuse`, während sie ausläuft (`drain()`)], [einen Aufruf, über die Leitung],
    [`too_many_refusals`], [diese Seite, `session::refuse`: die Gegenseite las ihre Ablehnungen nicht, mehr als `max_queued_refusals` blieben ungeschrieben (@kap-sitzung-ablehnungen)], [alle wartenden Aufrufe der Verbindung],
    [`operation_aborted` #klein[(Asio)]], [Abbruch durch den Aufrufer; `close()` oder Zerstören des Clients; Schließen eines Streams; eine pausierte Leseschleife findet die Verbindung geschlossen; ein abgebrochenes `async_stop`], [einen Aufruf, alle Aufrufe der Verbindung oder `async_stop`],
    [`already_started` #klein[(Asio)]], [ein zweites `async_next` auf demselben Stream], [dieses `async_next`],
    [`eof`, `connection_reset`, `broken_pipe` … #klein[(Asio)]], [Transport, beim Lesen, beim Schreiben oder beim Verbinden], [alle wartenden Aufrufe der Verbindung; `async_connect`],
    [`not_enough_memory`, `io_error` #klein[(`errc`)]], [diese Seite, `session::run`: Speichermangel beim Empfangen, Verteilen oder Starten einer Operation; eine Ausnahme ihres Stroms beim Starten einer Operation, die keine `system_error` ist (`error_code_for`)], [alle wartenden Aufrufe der Verbindung],
  ),
  caption: [Alle Fehlercodes, die ein Aufrufer sehen kann, wo sie entstehen und wen sie treffen.],
) <tab-fehler>

#figure(
  diagram(
    spacing: (10mm, 5.5mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, -0.9), klein[*Gegenseite*], stroke: none),
    node((1, -0.9), klein[*Sitzung dieser Seite*], stroke: none),
    node((2, -0.9), klein[*Aufruf*], stroke: none),
    node((0, 1.1), align(left)[
      Name unbekannt: #klein[`unknown_procedure`] \
      Argumente passen nicht: #klein[`invalid_arguments`] \
      Handler wirft: #klein[`procedure_failed`] \
      kein Platz frei: #klein[`overloaded`] \
      läuft aus: #klein[`shutting_down`]
    ], name: <g>, fill: hell(farbe.sitzung), width: 50mm),
    node((0, 3.3), align(center)[`pack_error` \ #klein[Fehlerobjekt `[code, text]`]], name: <pe>, fill: hell(farbe.protokoll), width: 34mm),
    node((1, 3.3), align(center)[`make_exception` \ #klein[übernimmt nur 4, 5, 6, 10, 11]], name: <me>, fill: hell(farbe.protokoll), width: 41mm),
    node((1, 0), align(center)[`receive()`, `refuse`, Transport \ #klein[`protocol_error`, `message_too_large`, \ `too_many_refusals`, `eof`, `broken_pipe` …]], name: <rx>, fill: hell(farbe.transport), width: 44mm),
    node((1, 1.65), align(center)[`fail_pending_calls` \ #klein[alle wartenden Aufrufe]], name: <fp>, fill: hell(farbe.sitzung), width: 36mm),
    node((2, 0), align(center)[`call_state`, `stream_state` \ #klein[`not_connected`, `timed_out`, \ `operation_aborted`]], name: <cs>, fill: hell(farbe.client), width: 38mm),
    node((2, 1.65), align(center)[Fehler im `pending_call` \ #klein[`exception_ptr` mit `system_error`]], name: <err>, fill: hell(farbe.fehler), width: 38mm),
    node((2, 2.75), align(center)[`retry()` \ #klein[noch einmal senden?]], name: <rt>, fill: hell(farbe.client), width: 38mm),
    node((2, 3.85), align(center)[`finish` \ #klein[Ergebnis umwandeln: `invalid_result`]], name: <fi>, fill: hell(farbe.client), width: 38mm),
    node((2, 4.95), align(center)[*Aufrufer* \ #klein[über das Token]], name: <c>, fill: hell(farbe.nutzer), width: 38mm),
    edge(<g>, <pe>, "-|>"),
    edge(<pe>, <me>, "-|>", klein[Leitung], label-side: right),
    edge(<me>, <err>, "-|>"),
    edge(<rx>, <fp>, "-|>", klein[`session::run`], label-side: left),
    edge(<fp>, <err>, "-|>"),
    edge(<cs>, <err>, "-|>"),
    edge(<err>, <rt>, "-|>"),
    edge(<rt>, <cs>, "-|>", bend: -60deg, klein[ja], dash: "dashed"),
    edge(<rt>, <fi>, "-|>", klein[nein], label-side: left),
    edge(<fi>, <c>, "-|>"),
  ),
  caption: [Woher Fehler kommen und wie sie den Aufrufer erreichen. Streams nehmen denselben Weg, werden aber nie erneut gesendet.],
) <abb-fehlerfluss>

@abb-fehlerfluss zeigt die Wege. Fehler der Gegenseite reisen als Fehlerobjekt über die Leitung und werden erst beim Aufrufer wieder zu einer Ausnahme. Fehler dieser Seite entstehen im Zustand des Aufrufs oder, für alle Aufrufe einer Verbindung zugleich, in der Leseschleife der Sitzung. Fast alle landen als `exception_ptr` im `pending_call` des Aufrufs. Dort entscheidet `retry()`, ob der Aufruf noch einmal gesendet wird (@kap-client-wiederholen), und erst `finish` wandelt das Ergebnis um und ruft den Completion Handler auf (@kap-client-ergebnis). Nur die Fehler, die ein einzelnes `async_next` betreffen, nimmt dessen eigener Zustand auf.

=== Fehler der Gegenseite

Auf der Gegenseite fängt `serve_request` alles, was beim Bearbeiten schiefgeht, und macht daraus eine Fehlerantwort:

#auszug("src/session.cpp", "        const auto it = self->handlers_->find(call->method);", zeilen: 17, markiert: ("error::unknown_procedure", "error::invalid_arguments", "error::procedure_failed"))

Die Reihenfolge der `catch`-Blöcke zählt: `invalid_arguments` ist selbst eine `std::runtime_error` und muss vor `std::exception` stehen. Die Argumente werden umgewandelt, bevor der Handler läuft (@kap-server-typloeschung); ein Fehler darin bedeutet also sicher, dass die Prozedur nicht lief. Eine Ausnahme, die keine `std::exception` ist, wird zu „unknown exception“. Wirft ein Handler selbst eine `system_error`, etwa weil sein eigener Aufruf an einen dritten Dienst mit `timed_out` scheiterte, kommt beim Aufrufer `procedure_failed` an; nur der Text verrät den ursprünglichen Fehler.

Beim Aufrufer macht `make_exception` aus dem Fehlerobjekt wieder eine Ausnahme:

#auszug("src/protocol.cpp", "std::exception_ptr make_exception(const msgpack::object &error_obj) {", zeilen: 19, markiert: ("case static_cast<int>",))

Übernommen werden nur die fünf Codes, die `remote` selbst sendet. Jeder andere Code, ein bloßer String, wie ihn andere Implementierungen von msgpack-rpc oft schicken, und jedes andere Objekt werden zu `procedure_failed` mit dem Text der Gegenseite (Tests „errors are carried as code and message“ und „errors from other msgpack-rpc implementations are reported as procedure_failed“). Damit kann die Gegenseite keinen Code melden, den nur diese Seite feststellen kann. Würde `make_exception` etwa ein `not_connected` (1) von drüben übernehmen, hielte diese Seite den Aufruf für nicht ausgeführt und sendete ihn womöglich erneut, obwohl der Handler drüben lief.

== Wie ein Fehler beim Aufrufer ankommt

Alle asynchronen Operationen von `remote` schließen mit einem `std::exception_ptr` als erstem Argument ab: ein Aufruf mit `void(std::exception_ptr, Result)` oder, ohne Ergebnis, mit `void(std::exception_ptr)`; `async_next` mit `void(std::exception_ptr, std::optional<T>)`; `async_connect` und `async_stop` mit `void(std::exception_ptr)`. Was der Aufrufer davon sieht, hängt vom Token ab (@kap-grundlagen-tokens):

- *`use_awaitable`, oder `deferred` in einer Coroutine:* Die Ausnahme wird beim `co_await` geworfen.
- *`use_future`:* `get()` wirft sie. Die blockierenden `client::call` und `stream::next` benutzen dieses Token und werfen deshalb ebenso.
- *Callback:* Er bekommt den `exception_ptr` als erstes Argument und entscheidet selbst, ob er ihn mit `std::rethrow_exception` auspackt.

```cpp
try {
    int sum = co_await client.async_call(api::add(1, 2));
} catch (const boost::system::system_error &ex) {
    if (ex.code() == remote::error::unknown_procedure) { /* … */ }
    if (ex.code() == remote::condition::retryable) { /* später noch einmal */ }
    std::cerr << ex.what() << '\n';   // enthält den Text der Gegenseite
}
```

`what()` enthält den Text der Gegenseite, die Meldung des Codes sowie Kategorie und Zahl, etwa „division by zero: procedure failed [remote:6]“. Erzeugt wird die Ausnahme dort, wo der Fehler festgestellt wird: `call_state::fail` wirft eine `system_error` und fängt sie sofort wieder, um sie als `exception_ptr` abzulegen. Scheitert schon das am Speicher, steht `std::bad_alloc` an ihrer Stelle.

#entscheidung(
  [Fehler als `exception_ptr` mit `system_error`],
  lage: [Asio meldet Fehler üblicherweise als `error_code`. Ein Fehler der Gegenseite bringt aber einen Text mit, etwa die Meldung einer Ausnahme im Handler, und der soll beim Aufrufer ankommen.],
  optionen: [(a) Signatur `void(error_code, T)`; der Text ginge verloren. (b) Eine eigene Hierarchie von Ausnahmeklassen. (c) Signatur `void(exception_ptr, T)` mit einer `system_error`, die Code und Text trägt.],
  wahl: [(c). Der Nutzer prüft den Code mit `==` gegen `remote::error`, eine Bedingung oder `boost::asio::error`, und `what()` enthält den Text der Gegenseite. In 0.3.0 ergab sich die Signatur aus `co_spawn` mit einer Coroutine. Seit Aufrufe mit `async_compose` arbeiten (@kap-client-op), legt `call_signature` sie ausdrücklich fest; geändert hat sie sich dabei nicht.],
  beleg: [Test „exceptions thrown by handlers are reported with their message“; #ort("include/remote/detail/call.h", "/// The completion signature of a call: void(std::exception_ptr, Result), or").],
)

== Bedingungen: `retryable` und `not_executed` <kap-fehler-bedingungen>

Ein Aufrufer, der einen Fehler bekommt, stellt meist eine von zwei Fragen: Kann ein neuer Versuch gelingen? Und: Hat die Gegenseite den Aufruf ausgeführt? Die Antwort hängt nicht am einzelnen Code, sondern an Gruppen von Codes, und diese Gruppen reichen über Kategorien hinweg. Ein abgebrochener Transport meldet sich mit einem Code des Betriebssystems, dessen Wert sich von Plattform zu Plattform unterscheidet. Seit 0.4.0 fasst `remote` die Antworten in zwei Fehlerbedingungen:

#auszug("include/remote/error.h", "/// Groups of errors that call for the same reaction", bis: "};")

Eine Fehlerbedingung (`error_condition`) ist in `boost::system` wie in `std` das Gegenstück zum Code: ein Paar aus Zahl und Kategorie, das nicht einen Fehler benennt, sondern eine Klasse von Fehlern. Vergleicht man einen Code mit einer Bedingung, fragt die Bibliothek beide Kategorien, ob der Code zur Bedingung gehört. Die Kategorie von `remote::condition` entscheidet das für Codes jeder Kategorie:

#auszug("src/error.cpp", "    bool equivalent(const boost::system::error_code &code, int value) const noexcept override {", bis: "        return false;")

Der Kommentar über der Klasse begründet die Namen von Asio: Die Codes des Betriebssystems unterscheiden sich zwischen den Plattformen, Asios Enumeratoren benennen sie portabel. `is_one_of` vergleicht genau, Code gegen Code. Ein Code gehört also zu einer Bedingung, wenn er in ihrer Liste steht, und kann zu beiden, einer oder keiner gehören (@tab-bedingungen).

#figure(
  table(
    columns: (1.6fr, auto, auto, 1fr),
    align: (left, center, center, left),
    table.header[Code][`retryable`][`not_executed`][portable Entsprechung],
    [`not_connected`], [ja], [ja], [`errc::not_connected`],
    [`protocol_error`], [–], [–], [`errc::protocol_error`],
    [`message_too_large`], [–], [–], [`errc::message_size`],
    [`unknown_procedure`], [–], [ja], [–],
    [`invalid_arguments`], [–], [ja], [–],
    [`procedure_failed`], [–], [–], [–],
    [`invalid_result`], [–], [–], [–],
    [`timed_out`], [ja], [–], [`errc::timed_out`],
    [`msgid_in_use` #klein[(nicht mehr gemeldet)]], [–], [–], [–],
    [`overloaded`], [ja], [ja], [–],
    [`shutting_down`], [ja], [ja], [–],
    [`too_many_refusals`], [ja], [–], [–],
    [`errc::not_enough_memory`, `errc::io_error`], [–], [–], [#klein[selbst portabel]],
    [Asio: `eof`, `connection_reset`, `connection_aborted`, `connection_refused`, `broken_pipe`, `not_connected`, `shut_down`, `timed_out`, `host_unreachable`, `network_down`, `network_reset`, `network_unreachable`], [ja], [–], [#klein[Sache ihrer eigenen Kategorie]],
    [Asio: `operation_aborted`], [–], [–], [#klein[Sache ihrer eigenen Kategorie]],
  ),
  caption: [Welche Codes zu welcher Bedingung gehören, und welche Codes von `remote` einer portablen Bedingung aus `boost::system::errc` gleichen.],
) <tab-bedingungen>

Die Zuordnung folgt den beiden Fragen:

- *`retryable`: Kann ein neuer Versuch gelingen?* Ja, wenn der Fehler am Zustand der Verbindung oder der Gegenseite lag und nicht am Aufruf selbst: keine Verbindung, Verbindung abgebrochen, keine Antwort in der Zeit, kein Platz frei, Gegenseite läuft aus, Gegenseite liest ihre Ablehnungen nicht (`too_many_refusals`). Nein, wenn derselbe Aufruf wieder scheitern würde: unbekannte Prozedur, falsche Argumente, eine Prozedur, die wirft, eine zu große Nachricht. Speichermangel und eine fremde Ausnahme des Stroms gehören zu keiner Bedingung, denn sie sagen nichts darüber, ob ein neuer Versuch gelingt. Ein abgebrochener Aufruf (`operation_aborted`) gehört nicht dazu, denn er wurde mit Absicht abgebrochen.
- *`not_executed`: Lief die Prozedur sicher nicht?* Ja, wenn der Aufruf nie gesendet wurde (`not_connected`) oder die Gegenseite ihn abwies, bevor der Handler lief (`unknown_procedure`, `invalid_arguments`, `overloaded`, `shutting_down`). Nein bei `timed_out` und bei Transportfehlern: Die Anfrage kann angekommen und ausgeführt worden sein, verloren ging nur die Antwort.

Erst beide zusammen beantworten, ob `remote` einen Aufruf von sich aus erneut senden darf:

#auszug("src/call.cpp", "    // A timeout leaves open whether the other side ran the call", zeilen: 7)

Erneut gesendet wird nur, was `retryable` ist, und davon nur, was idempotent ist (`remote::idempotent`) oder sicher nicht ausgeführt wurde. Ein nicht idempotenter Aufruf, dessen Antwort zu spät kam, endet mit `timed_out` (Test „calls that are not idempotent are not sent again after a timeout“), einer, dessen Verbindung abbrach, mit dem Fehler des Transports (Test „calls that are not idempotent fail with their connection“). Einer, der ohne Verbindung mit `not_connected` scheiterte, wird erneut gesendet (Test „calls that the other side did not run are sent again, even if not idempotent“), ein idempotenter auch nach einer Zeitüberschreitung (Test „idempotent calls that time out are sent again“). Wie Versuche und Wartezeiten ablaufen, zeigt @kap-client-wiederholen. Eigener Code kann dieselbe Regel anwenden:

```cpp
catch (const boost::system::system_error &ex) {
    if (ex.code() == remote::condition::retryable
        && ex.code() == remote::condition::not_executed) {
        // darf erneut gesendet werden, auch wenn die Prozedur nicht idempotent ist
    }
}
```

=== Portable Entsprechungen

Vier Codes von `remote` haben eine Entsprechung unter den portablen Bedingungen aus `boost::system::errc`. Die Kategorie bildet sie in `default_error_condition` darauf ab:

#auszug("src/error.cpp", "    // Makes the errors that have a portable counterpart compare equal to it, so that, for", zeilen: 17)

Damit ist `ec == boost::system::errc::timed_out` wahr, gleich ob `ec` die Zeitgrenze von `remote` meldet oder die des Betriebssystems (Test „errors with a portable counterpart compare equal to it“). Code, der `remote` nicht kennt, etwa eine allgemeine Fehlerbehandlung, erkennt so die Zeitüberschreitung. Gleich werden dadurch aber nur Code und Bedingung, nicht zwei Codes: `remote::error::timed_out == boost::asio::error::timed_out` bleibt falsch, denn zwei Codes vergleicht `boost::system` nach Kategorie und Zahl.

Der Unterschied zu `remote::condition`: `default_error_condition` ordnet jedem Code genau eine Bedingung zu, und zwar aus der Sicht seiner eigenen Kategorie. Eine Kategorie für Bedingungen entscheidet dagegen auch über fremde Codes. Deshalb kann `retryable` die Codes von Asio und vom Betriebssystem einschließen, ohne dass deren Kategorien davon wissen.

#entscheidung(
  [Bedingungen statt Listen von Codes],
  lage: [Ob ein Aufruf erneut gesendet werden darf, hängt vom Fehler ab. Viele dieser Fehler kommen vom Betriebssystem, mit Werten, die sich zwischen den Plattformen unterscheiden. `remote` braucht die Antwort selbst, für die eingebaute Wiederholung, und der Nutzer braucht sie in seinem eigenen Code.],
  optionen: [(a) Die Codes dokumentieren und jeden Aufrufer selbst vergleichen lassen. (b) Eine Funktion wie `is_retryable(error_code)`. (c) Fehlerbedingungen von `boost::system` mit einer eigenen Kategorie, verglichen mit `==`.],
  wahl: [(c). Der Vergleich `ec == remote::condition::retryable` liest sich wie der mit einer portablen Bedingung aus `errc`, gilt für Codes jeder Kategorie, und ein Code kann zu mehreren Bedingungen gehören. `call_state::retry` stellt dieselbe Frage, sodass die eingebaute Wiederholung und der Code des Nutzers gleich entscheiden.],
  beleg: [Tests „transient failures are retryable, wherever they come from“ und „errors before the procedure ran are not executed“; #ort("src/error.cpp", "    bool equivalent(const boost::system::error_code &code, int value) const noexcept override {").],
)

== Fehler ganzer Verbindungen <kap-fehler-verbindung>

Die meisten Fehler gehören zu genau einem Aufruf (@tab-fehler). Manche gehören zu keinem: Die Verbindung bricht ab, die Gegenseite schickt Unsinn, eine Nachricht ist zu groß, die Gegenseite liest ihre Ablehnungen nicht. Jeder davon beendet die Leseschleife der Sitzung, und die gibt den Grund an alle weiter:

#auszug("src/session.cpp", "        // Mostly a system_error, from receiving or dispatching", davor: 1, bis: "co_return reason;", markiert: ("error_code_for(std::current_exception())", "reason = self->conn_->write_error();"))

`fail_pending_calls` weckt jeden wartenden Aufruf und jeden Stream dieser Sitzung mit dem Grund; wie die Schleife sicher über die Tabelle läuft, zeigt @kap-nebenlaeufigkeit-fail. `cancel_incoming_calls` bricht die Handler ab, die für die Gegenseite laufen (@kap-sitzung-ende).

Den Grund bestimmt zuerst die Ausnahme. Eine `system_error` bringt ihren Code mit, jede andere übersetzt `error_code_for`:

#auszug("include/remote/detail/any_stream.h", "inline boost::system::error_code error_code_for(const std::exception_ptr &ex) noexcept {", davor: 4)

Speichermangel, etwa beim Anlegen eines eingehenden Aufrufs, wird zu `errc::not_enough_memory`. Jede andere Ausnahme kann nur ein eigener Strom werfen, wenn er eine Operation startet; sie wird zu `errc::io_error`. Als Ausnahme erreicht sie dieses `catch` allerdings nicht mehr: `any_stream` schließt eine Operation, deren Start wirft, mit dem Code der Ausnahme ab (@kap-verbindung-strom-ausnahmen), und `write_queued()` schließt die Verbindung mit ihm, wenn ein Schreibvorgang nicht startet (@kap-verbindung-senden). Die Leseschleife erfährt den Code dann als `system_error` aus `receive()` oder als Fehler des Schreibens. Darum steht `error_code_for` bei `any_stream`, wo es zuerst gebraucht wird. Bis 0.4.0 meldete die Sitzung beides als `protocol_error` und schob so der Gegenseite zu, was diese Seite traf (F37). Fehler von msgpack kommen hier nicht an: `receive()` macht aus ihnen schon `protocol_error` oder `message_too_large` (@kap-verbindung-receive). Den Weg prüfen die Tests „a connection that ends for an exception tells which“, mit einem Strom, dessen zweiter Schreibvorgang `bad_alloc` oder eine `std::runtime_error` wirft, und „a connection whose stream throws when a read starts tells why it ended“, mit einem, dessen zweites Lesen wirft.

Dann zählt, ob ein Schreibvorgang gescheitert ist. Scheitert einer, während die Verbindung offen ist, merkt sie sich den Fehler und schließt sich (@kap-verbindung-senden). Ein Lesen, das gerade wartet, endet daraufhin mit `operation_aborted`, nur weil die Verbindung geschlossen wurde. Dieser Code gehört zu keiner Bedingung und sähe aus wie ein Abbruch mit Absicht. Deshalb ersetzt der Fehler des Schreibens, etwa `broken_pipe`, den des Lesens. Er ist `retryable` wie jeder Abbruch der Verbindung, und ein idempotenter Aufruf wird erneut gesendet. Bis 0.4.0 scheiterten die Aufrufe hier mit `operation_aborted` (F36, Test „calls fail with the error of the write that broke their connection“).

#vorsicht[Eine Ausnahme beim Starten eines Lesevorgangs erreichte dieses `catch` bis nach 0.4.0 nicht. Asio startet die Operation, auf die `co_await` wartet, erst, wenn die Coroutine angehalten ist: in `awaitable_frame_base::resume()`, nach `coro_.resume()`, außerhalb ihres Rumpfs. Die Ausnahme verließ `run()` des `io_context`, und die Leseschleife wurde nie fortgesetzt; sie schloss die Verbindung nicht und ließ keinen wartenden Aufruf scheitern (F42). Seither verwandelt `any_stream` sie in den Fehler, mit dem das Lesen endet (@kap-verbindung-strom-ausnahmen). Nur ein Strom, der den Handler übernimmt und trotzdem wirft, umgeht das. Er verletzt die Regeln von Asio, und `any_stream` bleibt nichts abzuschließen.]

Seit beide Enden Sitzungen sind, gilt das auf beiden Seiten gleich: Auch ein Server, der über Peers die Gegenseite aufruft, erfährt so vom Ende der Verbindung, und seine wartenden Aufrufe scheitern mit dem Grund. Der Gegenseite melden kann die Seite, die den Fehler bemerkt, ihn aber nicht. Ohne gültige Nachricht gibt es keine Nachrichten-ID, an die eine Fehlerantwort gehen könnte; die Seite schließt die Verbindung, und die Gegenseite sieht einen Transportfehler. Schickt ein Client einem Server eine zu große Nachricht, scheitern die Aufrufe des Clients deshalb mit `eof` oder `connection_reset` (Test „servers close connections that send oversized messages“). Ist umgekehrt die Antwort zu groß, scheitern sie mit `message_too_large` (Test „clients reject oversized responses“). Betroffen ist immer nur diese eine Verbindung; alle anderen laufen weiter (Test „malformed input closes only the offending connection“).

Was danach kommt, hängt vom Ende ab, an dem der Aufrufer sitzt. Ein Client ohne `reconnect` bleibt getrennt: Jeder neue Aufruf scheitert mit `not_connected`, bis der Nutzer wieder verbindet (Test „calls fail when the client is not connected“). Mit `reconnect` verbindet sich der Client selbst neu. Bis dahin scheitern Aufrufe ebenfalls mit `not_connected`, und weil das `retryable` und `not_executed` ist, können sie die Pause mit `max_attempts` überbrücken (@kap-client-wiederverbinden). Ein Peer kommt nie zurück; seine Aufrufe scheitern von da an mit `not_connected` (Test „calls through a peer fail once its connection is closed“, @kap-peer-lebensdauer).

=== Fehler eines Streams

Ein Stream ist ein Aufruf mit vielen Ergebnissen (@kap-streams-leser) und meldet seine Fehler über `async_next`. Dabei gelten vier Besonderheiten:

- *Der Fehler kommt nach den Elementen.* Was vor dem Fehler eintraf, bekommt der Leser zuerst. Erst wenn der Puffer leer ist, meldet `async_next` den Fehler, und danach jedes weitere Mal (Test „a generator that throws fails its stream after the items before it“). Wirft der Generator der Gegenseite, ist es `procedure_failed` mit dem Text seiner Ausnahme (@kap-streams-schreiber).
- *Manche Fehler treffen nur ein `async_next`.* Ein abgebrochenes `async_next` meldet `operation_aborted`, nimmt kein Element und lässt den Stream, wie er war. Ein zweites `async_next`, während schon eines wartet, scheitert mit `already_started` (Test „only one async_next may wait on a stream at a time“). Ein Element, das nicht in den deklarierten Typ passt, scheitert mit `invalid_result`; es ist dann verbraucht, und das nächste `async_next` liefert das nächste Element.
- *Ein Verstoß gegen den Kredit trifft nur diesen Stream.* Schickt die Gegenseite mehr Elemente, als Platz zugesagt war, scheitert der Stream mit `protocol_error`, und die Gegenseite bekommt ein `remote.cancel`. Die Verbindung bleibt bestehen (Test „items beyond the room granted fail a stream with protocol_error“, @kap-streams-kredit).
- *Ein Stream wird nie erneut gesendet*, auch wenn `max_attempts` es für Aufrufe erlaubt.

== Abgewiesene Aufrufe: `overloaded` und `shutting_down`

Zwei Codes sind seit 0.4.0 neu. Beide schickt eine Seite, die eine Anfrage liest, aber nicht bearbeitet:

#auszug("src/session.cpp", "void session::refuse(std::uint32_t msgid) {", markiert: ("error::too_many_refusals", "error::shutting_down", "error::overloaded"))

- *`overloaded`:* Die Seite bearbeitet schon `max_in_flight` Aufrufe der Gegenseite. Normalerweise hört sie dann einfach auf zu lesen, und der Gegendruck wirkt über den Transport. Wartet sie aber selbst auf Antworten oder auf Kredit, muss sie weiterlesen, sonst verklemmten sich Rückrufe. Die Anfragen, die dabei ankommen, weist sie ab (@kap-sitzung-gegendruck). Laut Commit f02b281 hält das den Speicher begrenzt und lässt einen verschachtelten Aufruf in eine Seite am Limit scheitern, statt auf einen Platz zu warten, den sein eigener Aufrufer hält. Was die Ablehnungen selbst an Speicher belegen, zeigt @tab-speicher. Liest die Gegenseite sie nicht, schließt die Seite nach `max_queued_refusals` ungeschriebenen Ablehnungen die Verbindung, und ihre eigenen Aufrufe scheitern mit `too_many_refusals` (@kap-sitzung-ablehnungen).
- *`shutting_down`:* Die Seite läuft aus, etwa weil der Server mit `async_stop` anhält (@kap-sitzung-auslaufen, @kap-server-stopp). Aufrufe, die schon laufen, laufen zu Ende; neue weist sie ab, auch unterhalb des Limits.

Beide sind `retryable` und `not_executed`: Der Handler lief nicht. Der Aufruf darf also auch ohne `remote::idempotent` erneut gesendet werden, und ein Client mit `max_attempts` tut das von selbst, mit wachsender Wartezeit. Die Tests „calls beyond max_in_flight are refused while the connection waits for a response“ und „calls that arrive while a server stops are refused“ prüfen den Code und beide Bedingungen. Eine Benachrichtigung, die in derselben Lage ankommt, wird verworfen; es gibt keine Antwort, mit der sie sich abweisen ließe.

== Fehler beim Einrichten

Fehler, die im Programm stecken und nicht von der Gegenseite kommen, meldet `remote` so früh wie möglich, in drei Stufen.

*Beim Übersetzen.* Was der Compiler prüfen kann, prüft er: einen Handler, der nicht zur Signatur der Prozedur passt; einen Namen mit dem reservierten Präfix „remote.“; Ergebnis- und Argumenttypen, die msgpack nicht serialisieren kann; eine Stream-Prozedur, die mit `async_call` statt mit `open` aufgerufen oder als Benachrichtigung gesendet wird. Die Constraints `handler_for` und `synchronous_handler_for` erklärt @kap-server-typloeschung, die Techniken dahinter und die `static_assert`s mit ihren Meldungen @kap-techniken.

*Sofort, als `std::logic_error`.* Was erst zur Laufzeit feststeht, aber ein Fehler im Programm ist, wirft die aufgerufene Funktion selbst, synchron:

- `add_procedure` für einen Namen, der schon registriert ist, auf Client und Server;
- `add_procedure` auf dem Client nach dem Verbinden, auf dem Server nach `start()`;
- ein zweites `start()`, und `serve()` vor `start()`;
- `local_endpoint()` auf einem Server ohne TCP-Endpunkt;
- `async_next` auf einem leeren Stream, also einem leer erzeugten, verschobenen oder geschlossenen.

Das prüfen die Tests „clients reject procedures added after connecting“, „clients reject a procedure registered twice“, „servers reject a procedure registered twice“, „servers reject a second start“, „servers reject procedures added after start“ und „empty streams cannot be read“. Eine `logic_error` passt hier besser als eine `system_error`: Ein solcher Fehler hat keinen Code, auf den ein Programm sinnvoll reagieren könnte, und ein neuer Versuch macht ihn nicht besser. Er gehört behoben, nicht behandelt.

*Aus der Umgebung, als `system_error`.* Ein belegter Port kommt als `system_error` aus dem Konstruktor des `server`, der den Endpunkt bindet. Fehler beim Verbinden kommen aus `async_connect` wie jeder andere asynchrone Fehler. Scheitert schon die erste Verbindung, versucht es der Client auch mit `reconnect` nicht von selbst wieder.

== Stille Fehler

An einigen Stellen meldet `remote` einen Fehler absichtlich niemandem. Jede trägt einen Kommentar mit Begründung, und wo ein leerer `catch`-Block steht, ein `NOLINT(bugprone-empty-catch)`, damit clang-tidy ihn nicht als vergessene Fehlerbehandlung meldet.

- *Benachrichtigungen.* `notify` meldet keine Fehler, auf dem Client so wenig wie auf einem Peer. Ohne Verbindung, nach dem Ende einer Sitzung oder auf einer Verbindung, die gerade schließt, wird eine Benachrichtigung verworfen. Auf der Gegenseite verschluckt `serve_notification` jede Ausnahme des Handlers und übergeht Namen, die sie nicht kennt. Am Limit oder beim Auslaufen verwirft `dispatch` die Benachrichtigung, und eine Benachrichtigung an eine Stream-Prozedur startet deren Handler gar nicht (Test „notifications of stream procedures do not run their handlers“). So sieht es msgpack-rpc vor: Eine Benachrichtigung hat keine Antwort, also auch keine Fehlerantwort.
- *Nachrichten, die niemandem gehören.* Eine Antwort auf eine unbekannte Nachrichten-ID, die späte Antwort auf einen aufgegebenen Aufruf, ein `remote.cancel` oder `remote.credit` für eine schon beantwortete Anfrage, ein Element für einen Stream, den niemand mehr liest, oder eine dieser Erweiterungen mit unpassenden Parametern: All das übergeht die Sitzung, und die Verbindung läuft weiter. Erst eine Nachricht, die gar kein msgpack-rpc ist, beendet sie.
- *Annehmen und Wiederverbinden.* Scheitert `async_accept`, laut Kommentar typischerweise weil dem Prozess die Dateideskriptoren ausgehen, wartet der Server 100 ms und nimmt weiter an. Ein gescheiterter Versuch, neu zu verbinden, verlängert nur die Wartezeit bis zum nächsten. Ein Stream, den `serve()` einem schon angehaltenen Server übergibt, wird geschlossen.
- *Speichermangel, wo nichts werfen darf.* Einige Stellen laufen in `noexcept`-Funktionen und fangen deshalb das Scheitern einer Allokation. Kann `abandon_call` das `remote.cancel` nicht senden, läuft der Handler auf der Gegenseite zu Ende. Kann `grant_credit` keinen Kredit senden, versucht es das nächste genommene Element wieder. Kann der `cancellation_forwarder` den Abbruch nicht auf den Strand schicken, endet die Operation, als wäre sie nicht abgebrochen worden.
- *Destruktoren.* `~client` und `~server` fangen alles, was `close()` oder `stop()` werfen könnten, denn ein Destruktor darf nicht werfen. Beide werfen nur, wenn sie keine Arbeit mehr einreihen können, etwa bei Speichermangel; dann schließt der `io_context` die Verbindungen, wenn er stirbt.

#fragen(
  [Welche drei Teile machen `remote::error` zu einem Fehlercode von `boost::system`, und welche Werte gehen über die Leitung?],
  [Was ist eine Fehlerbedingung, wie entscheidet `remote`, ob ein Code zu `retryable` oder `not_executed` gehört, und was unterscheidet das von `default_error_condition`?],
  [Warum ist `timed_out` zwar `retryable`, aber nicht `not_executed`, und welche Regel folgt daraus für das erneute Senden?],
  [Welche Fehler treffen einen einzelnen Aufruf, welche alle Aufrufe einer Verbindung, und was sieht ein Client, dessen Server eine zu große Nachricht bekommt?],
  [Wann weist eine Seite einen Aufruf mit `overloaded` ab, wann mit `shutting_down`, und warum darf ein Aufrufer beide erneut senden?],
  [Wie kommt der Text einer Ausnahme aus einem Handler beim Aufrufer an, und warum übernimmt `make_exception` nur fünf Codes?],
  [Welche Fehler im Programm meldet schon der Compiler, welche eine `std::logic_error`, und welche Fehler beim Einrichten kommen als `system_error`?],
  [Wo verschluckt `remote` Fehler absichtlich, und warum?],
  [Mit welchem Grund scheitern die Aufrufe einer Verbindung, deren Schreiben scheitert, und mit welchem bei Speichermangel? Warum nicht mit `operation_aborted` und `protocol_error`?],
)
