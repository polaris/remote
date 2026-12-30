#import "../../vorlage.typ": *

= Der Client <kap-client>

Der Client verbindet sich mit einem Server, schickt Anfragen, ordnet die Antworten den wartenden Aufrufen zu und setzt Zeitgrenzen und Abbrüche durch. Sein Code steht in `client.h` (die Templates) und `client.cpp`. Das Herz ist eine Coroutine von 30 Zeilen, `transact`, und ein Trick: Jeder wartende Aufruf wartet auf einen Timer.

== Der Zustand <kap-client-zustand>

#auszug("include/remote/client.h", "    const boost::asio::any_io_executor executor_;", bis: "    std::unordered_map<std::uint32_t, pending_call *> pending_calls_;")

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Mitglied][Inhalt][Geschützt durch],
    [`executor_`], [Der Executor, den der Nutzer übergab. Nur für `get_executor()`.], [unveränderlich],
    [`strand_`], [Der Strand, auf dem alles Weitere läuft.], [unveränderlich],
    [`options_`], [Grenzen und `call_timeout`.], [unveränderlich],
    [`next_msgid_`], [Zähler für Nachrichten-IDs.], [`std::atomic`],
    [`connection_`], [Die aktuelle Verbindung oder leer.], [Strand],
    [`pending_calls_`], [Wartende Aufrufe, nach msgid. Zeigt auf `pending_call` in den Frames der wartenden Coroutinen.], [Strand],
  ),
  caption: [Der Zustand von `client_impl`.],
)

Nur `next_msgid_` wird außerhalb des Strands berührt: `async_call` holt die ID auf dem Thread des Aufrufers (@kap-client-msgid). Alles andere ist veränderlich nur auf dem Strand und braucht deshalb keinen Lock.

== Verbinden

#auszug("src/client.cpp", "boost::asio::awaitable<void> client_impl::connect(std::shared_ptr<client_impl> self, std::string host,")
#auszug("src/client.cpp", "void client_impl::attach(")

Es gibt zwei Varianten von `connect`: mit einem fertigen Endpunkt und mit Hostname und Dienst, die erst aufgelöst werden. Beide legen den Socket auf dem Strand an und übergeben ihn an `attach`. `attach` schließt eine vorhandene Verbindung, legt die neue an und startet für sie eine Leseschleife.

Ein Client kann also neu verbinden. Die Aufrufe, die noch auf der alten Verbindung warten, schlagen fehl: Das Schließen beendet die alte Leseschleife, und die lässt genau die Aufrufe dieser Verbindung scheitern (@kap-client-empfang). Dafür merkt sich jeder wartende Aufruf, auf welcher Verbindung er gesendet wurde.

== Ein Aufruf beginnt

#auszug("include/remote/client.h", "template<typename Result, typename Token>", bis: "            std::forward<Token>(token));", markiert: ("impl_->next_msgid()", "detail::pack_request(msgid"))

`async_call` läuft noch auf dem Thread des Aufrufers. Es holt eine msgid, packt die vollständige Anfrage und erzeugt die Coroutine `call<Result>`, aber startet sie nicht selbst: Das tut `co_spawn` auf dem Strand. Was `async_call` zurückgibt, bestimmt das Token (@kap-grundlagen-tokens).

=== Das Ergebnis umwandeln <kap-client-ergebnis>

#auszug("include/remote/client.h", "boost::asio::awaitable<Result> client_impl::call(std::shared_ptr<client_impl> self, std::uint32_t msgid,")

`call<Result>` ist der einzige Teil des Wartens, der den Ergebnistyp kennt. Er überlässt alles `transact` und wandelt am Ende das msgpack-Objekt mit `as<Result>()` um. Passt es nicht, wirft msgpack `type_error`, und daraus wird `invalid_result`. Bei `void` gibt es nichts umzuwandeln; die Antwort zeigt nur, dass der Aufruf fertig ist.

== `transact`: senden und warten <kap-client-transact>

#auszug("src/client.cpp", "// A call waiting for its response.", bis: "};", davor: 0)

Ein `pending_call` ist der Treffpunkt zwischen dem wartenden Aufruf und der Leseschleife. Er liegt im Frame der wartenden Coroutine, nicht auf dem Heap, und `pending_calls_` enthält nur einen Zeiger darauf.

#auszug("src/client.cpp", "boost::asio::awaitable<msgpack::object_handle> client_impl::transact(", markiert: ("pending_calls_.emplace", "scope_exit unregister", "call.signal.async_wait"))

Schritt für Schritt:

+ *Verbunden?* Ohne offene Verbindung scheitert der Aufruf sofort mit `not_connected`.
+ *Frist berechnen.* Eine Zeitgrenze an der `invocation` gilt vor `call_timeout` des Clients (@kap-client-fristen).
+ *Eintragen.* Der `pending_call` kommt unter seiner msgid in die Tabelle. Ist die ID schon belegt, scheitert der Aufruf mit `msgid_in_use` (@kap-client-msgid).
+ *Austragen sichern.* `boost::scope::scope_exit` trägt den Aufruf auf jedem Weg aus der Coroutine wieder aus: bei Erfolg, bei einer Ausnahme und auch dann, wenn der Frame zerstört wird, ohne dass die Coroutine je fortsetzt. Darum ist der rohe Zeiger in der Tabelle sicher: Er verschwindet, bevor das Objekt verschwindet, auf das er zeigt.
+ *Senden.* `send()` stellt die Anfrage in die Schreib-Queue der Verbindung.
+ *Warten.* Die Coroutine wartet auf den Timer. Wie sie danach erkennt, was passiert ist, beschreibt der nächste Abschnitt.
+ *Ergebnis zurückgeben.* Die Antwort ist ein `object_handle` für die ganze Nachricht, das Ergebnis nur ein Teil davon. `transact` baut deshalb ein neues Handle aus dem Ergebnisobjekt und der Zone der Antwort: `{call.result, std::move(call.response.zone())}`. So wandert die Zone mit dem Ergebnis zu `call<Result>`.

== Der Timer als Signal <kap-client-timer>

Ein wartender Aufruf muss auf drei Ereignisse reagieren: Die Antwort kommt, die Frist läuft ab, oder der Aufrufer bricht ab. Asio bietet kein fertiges „Ereignis“, auf das eine Coroutine warten könnte. `remote` nimmt stattdessen einen `steady_timer`, der zur Frist abläuft, und unterscheidet die Fälle über das Ergebnis des Wartens und das Feld `done`.

#figure(
  table(
    columns: (1.4fr, auto, auto, 1fr),
    table.header[Der Timer wacht auf, weil …][Ergebnis von `async_wait`][`done`][Der Aufruf …],
    [die Antwort kam und `complete()` ihn abbrach], [`operation_aborted`], [true], [liefert das Ergebnis oder den Fehler aus der Antwort],
    [die Frist ablief], [Erfolg], [false], [scheitert mit `timed_out`],
    [der Aufrufer abbrach, etwa mit `|| timer`], [`operation_aborted`], [false], [scheitert mit `operation_aborted`],
    [die Verbindung endete; `fail_pending_calls` rief `complete()`], [`operation_aborted`], [true], [scheitert mit dem Grund aus `error`],
  ),
  caption: [Wie `transact` die Fälle unterscheidet. Entscheidend ist `done`, nicht das Ergebnis des Wartens.],
) <tab-timer>

Ohne Frist läuft der Timer bis `time_point::max()`, also nie ab. Dann gibt es nur noch die Fälle Antwort, Abbruch und Verbindungsende.

#vorsicht[Ein Wettlauf ist eingebaut und wird richtig entschieden: Läuft die Frist ab und kommt im selben Moment die Antwort, steht der Handler des Timers womöglich schon mit „Erfolg“ in der Warteschlange, wenn `complete()` ihn abbrechen will. `cancel()` wirkt dann nicht mehr. Weil `transact` nach dem Aufwachen zuerst `done` prüft, gewinnt trotzdem die Antwort, sobald sie vor dem Fortsetzen eingetragen wurde.]

Den Abbruch durch den Aufrufer muss `remote` nicht selbst einbauen. `co_spawn` verbindet den Cancellation Slot des Tokens mit der Coroutine, und die Coroutine reicht einen Abbruch an die Operation weiter, auf die sie gerade wartet, also an `async_wait`. Abbruch pro Aufruf gibt es dadurch ohne eigenen Code.

#entscheidung(
  [Ein Timer als Signal],
  lage: [Ein wartender Aufruf braucht ein Objekt, auf das er warten kann und das andere aufwecken können, mit Frist und mit Abbruch.],
  optionen: [(a) `experimental::channel` oder eine Promise. Experimentell bzw. ohne Frist. (b) Ein eigener Completion Handler je Aufruf, in der Tabelle gespeichert. Viel Code für Abbruch und Lebensdauer. (c) Ein `steady_timer`, dessen Ablauf die Frist ist und dessen `cancel()` das Aufwecken.],
  wahl: [(c). Frist, Aufwecken und Abbruch fallen in einen einzigen Wartepunkt. Der Unterschied zwischen den Fällen steckt in `done`.],
  beleg: [`pending_call` in #ort("src/client.cpp", "struct client_impl::pending_call {"). Tests: „late responses to cancelled calls are discarded“, „calls cancelled by the caller report operation_aborted rather than timed_out“, die Tests mit `[timeout]`.],
)

#figure(
  sequenz(
    (([Aufrufer], farbe.nutzer), ([`transact`], farbe.client), ([`connection`], farbe.transport), ([Server], farbe.server), ([`receive_responses`], farbe.client)),
    (
      (0, 1, [`co_spawn(strand, call)`]),
      (1, 1, [eintragen, `scope_exit`], farbe.client),
      (1, 2, [`send(request)`]),
      (1, 1, [`co_await signal.async_wait`], farbe.client),
      (2, 3, [`[0, 7, "add", [1, 2]]`], farbe.transport),
      (3, 2, [`[1, 7, nil, 3]`], farbe.transport),
      (2, 4, [`receive()` liefert Handle]),
      (4, 4, [msgid 7 finden, Ergebnis ablegen], farbe.client),
      (4, 1, [`complete()`: `done`, `cancel()`]),
      (1, 1, [wacht auf, `done` ist true], farbe.client),
      (1, 0, [Handle → `as<int>()` → 3]),
    ),
    breite: 3.1,
  ),
  caption: [Ein Aufruf aus der Sicht des Clients. Alles in den Spalten `transact` und `receive_responses` läuft auf dem Strand des Clients.],
) <abb-client-sequenz>

== Antworten empfangen <kap-client-empfang>

#auszug("src/client.cpp", "boost::asio::awaitable<void> client_impl::receive_responses(")

Je Verbindung läuft eine Leseschleife. Sie zerlegt jede Nachricht, verwirft alles, was keine Antwort ist, und sucht den wartenden Aufruf. Findet sie keinen, war der Aufruf abgebrochen oder abgelaufen und hat sich schon ausgetragen. Die späte Antwort wird verworfen, und der nächste Aufruf mit einer anderen ID bekommt trotzdem seine eigene. Zwei Tests prüfen genau das.

Bei Erfolg legt die Schleife das Ergebnis und das ganze Handle im `pending_call` ab, bei einem Fehler die Ausnahme aus `make_exception`. Dann ruft sie `complete()`.

Endet die Schleife, weil die Verbindung abbrach, das Format kaputt war oder eine Grenze verletzt wurde, schließt sie die Verbindung, setzt `connection_` zurück, falls es noch diese Verbindung ist, und lässt alle Aufrufe dieser Verbindung scheitern:

#auszug("src/client.cpp", "void client_impl::fail_pending_calls(")

Warum darf diese Schleife über `pending_calls_` laufen, während `complete()` Coroutinen aufweckt, die sich selbst aus der Tabelle austragen? Weil `cancel()` den Handler nur in die Warteschlange stellt (@kap-grundlagen-asio). Die geweckten Coroutinen laufen auf demselben Strand, also erst, wenn die Schleife fertig ist. @kap-nebenlaeufigkeit-fail zeigt den Ablauf im Einzelnen.

== Fristen <kap-client-fristen>

#auszug("src/client.cpp", "// The point in time a call times out.", bis: "    return now + timeout;", davor: 0)

Null oder negativ heißt: keine Frist. Bemerkenswert ist der Schutz vor Überlauf. `steady_clock` zählt in Nanosekunden. `std::chrono::milliseconds::max()` in Nanosekunden umgerechnet und auf `now()` addiert, läuft über und ergäbe einen Zeitpunkt in der Vergangenheit, also eine sofort abgelaufene Frist. `deadline_after` vergleicht deshalb in Millisekunden mit dem, was bis `time_point::max()` noch Platz hat, und behandelt zu große Werte wie „keine Frist“.

Es gibt zwei Quellen für eine Frist:

- `options::call_timeout` gilt für jeden Aufruf des Clients.
- `invocation::with_timeout(t)` gilt für einen Aufruf und ersetzt `call_timeout`, auch nach oben. `with_timeout(0ms)` schaltet die Frist für diesen Aufruf ab.

`with_timeout` ist ein Member mit `&&`-Qualifizierer. Es lässt sich nur auf einem temporären Objekt aufrufen, etwa `add(1, 2).with_timeout(1s)`, und gibt die `invocation` verschoben zurück.

#vorsicht[Eine Frist ist lokal. `timed_out` heißt nur, dass keine Antwort rechtzeitig kam, nicht, dass der Server den Aufruf nicht ausgeführt hat. Wer nach einem `timed_out` wiederholt, führt die Prozedur womöglich zweimal aus. Für Prozeduren, die nicht idempotent sind, ist das ein Unterschied.]

== Nachrichten-IDs <kap-client-msgid>

#auszug("src/client.cpp", "std::uint32_t client_impl::next_msgid() noexcept {")

Die ID wird auf dem Thread des Aufrufers vergeben, nicht auf dem Strand, weil `async_call` die vollständige Anfrage schon dort packt und die ID darin steht. Der Zähler ist atomar, weil mehrere Threads gleichzeitig `async_call` aufrufen dürfen. `memory_order_relaxed` genügt: Es kommt nur darauf an, dass jeder Aufruf eine andere Zahl bekommt. Über den Zähler werden keine anderen Daten veröffentlicht.

Nach $2^32$ Aufrufen läuft der Zähler über und beginnt wieder bei 0. Wartet dann noch ein sehr alter Aufruf ohne Frist mit derselben ID, wäre die Zuordnung mehrdeutig.

#entscheidung(
  [Belegte msgid: Fehler statt Verwechslung],
  lage: [Bis Version 0.2.0 ignorierte `emplace` sein Ergebnis. Bei einer doppelten ID ging die Antwort an den alten Aufruf, und das Austragen des neuen löschte den Eintrag des alten.],
  optionen: [(a) Auf dem Strand eine freie ID suchen und die Anfrage neu packen. Die ID steht aber schon in den Bytes. (b) Den Kopf der Anfrage erst auf dem Strand packen. Ändert die Aufteilung zwischen Header und Quelldatei. (c) Den neuen Aufruf mit einem eigenen Fehler scheitern lassen.],
  wahl: [(c), `msgid_in_use`. Der Fall braucht $2^32$ Aufrufe, während einer davon noch wartet. Der alte Aufruf bekommt weiterhin seine eigene Antwort.],
  beleg: [#ort("src/client.cpp", "if (!self->pending_calls_.emplace(msgid, &call).second) {"). Test: „calls fail when their msgid is still in use“, der den Zähler über `client_test_access` zurücksetzt.],
)

== Benachrichtigen, schließen, blockieren

#auszug("src/client.cpp", "void client_impl::notify(msgpack::sbuffer notification) {")
#auszug("src/client.cpp", "void client_impl::close() {")

`notify` und `close` laufen nicht als Coroutine, sondern über `dispatch` auf dem Strand. Läuft der Aufrufer schon auf dem Strand, geschieht es sofort, sonst kommt es in die Warteschlange. Beide halten mit `shared_from_this()` die Implementierung am Leben. Eine Benachrichtigung auf einem Client ohne Verbindung geht stillschweigend verloren, wie es die Spezifikation für Benachrichtigungen vorsieht: kein Ergebnis, keine Fehlermeldung.

`close` schließt die Verbindung und setzt `connection_` zurück. Die Leseschleife endet daraufhin mit `operation_aborted`, und alle wartenden Aufrufe scheitern mit diesem Code. Der Destruktor von `client` ruft `close()` auf.

Das blockierende `call` ist `async_call` mit `use_future` und `get()`:

#auszug("include/remote/client.h", "Result client::call(const invocation<Result> &call) {", zeilen: 3)

#vorsicht[`call()` darf nicht auf einem Thread laufen, der den `io_context` betreibt. Der Thread blockiert in `get()`, und niemand führt mehr die Coroutine aus, die das Future erfüllen würde. Betreibt nur dieser eine Thread den `io_context`, ist das ein sicherer Deadlock.]

#fragen(
  [Welcher Teil des Zustands von `client_impl` wird außerhalb des Strands berührt, und wie ist er geschützt?],
  [Warum ist es sicher, dass `pending_calls_` rohe Zeiger auf Objekte in Coroutinen-Frames enthält?],
  [Wie unterscheidet `transact` eine Antwort, eine abgelaufene Frist und einen Abbruch?],
  [Was passiert mit einer Antwort, die kommt, nachdem ihr Aufruf abgelaufen ist?],
  [Warum gewinnt die Antwort, wenn sie gleichzeitig mit dem Ablauf der Frist kommt?],
  [Warum würde `now() + milliseconds::max()` eine sofort abgelaufene Frist ergeben?],
  [Warum wird die msgid auf dem Thread des Aufrufers vergeben, und warum genügt `memory_order_relaxed`?],
  [Warum führt `client.call()` auf dem einzigen Thread des `io_context` zum Deadlock?],
)
