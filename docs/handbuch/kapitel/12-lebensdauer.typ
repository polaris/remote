#import "../../vorlage.typ": *

// The table of who keeps what alive is long: let tables break across pages.
#show figure.where(kind: table): set block(breakable: true)

= Lebensdauer und Speicher <kap-lebensdauer>

In asynchronem C++ sind die meisten schweren Fehler Fehler der Lebensdauer: Ein Objekt stirbt, während eine Operation noch darauf zugreifen will. Der Compiler hilft dabei kaum, und die Fehler zeigen sich selten und an anderer Stelle. Dieses Kapitel sammelt alle Stellen in `remote`, an denen die Lebensdauer eine Rolle spielt, und die Regel, die jede von ihnen absichert. Seit 0.4.0 sind es mehr geworden: die Sitzung, die beiden Enden gehört, der Zustand eines Aufrufs mit dem Allocator seines Handlers, der Platz eines eingehenden Aufrufs, der Peer, der Stream und die In-Memory-Pipe. Das Objektmodell mit seinen Besitzkanten zeigt @abb-objekte; hier geht es darum, warum jede Kante so ist, wie sie ist.

== Die Grundregel

*Wer wartet, besitzt.* Jede Coroutine und jeder Callback, der später weiterläuft, hält einen `std::shared_ptr` auf jedes Objekt, das er danach noch braucht. Nichts wird über eine Referenz oder einen rohen Zeiger über ein `co_await` hinweg benutzt, außer an Stellen, an denen ein anderer Mechanismus die Lebensdauer beweist. Davon gibt es vier Arten, und jede ist unten einzeln begründet:

- *Die Sitzung kennt Aufrufe per Adresse:* einen `pending_call *` je eigenem und einen `incoming_call *` je fremdem Aufruf. Wer den Aufruf besitzt, trägt ihn auf jedem Weg wieder aus.
- *Ein Kontext zeigt auf seinen Aufruf, ein Handler wird über einen Zeiger in die Handler-Tabelle aufgerufen.* Beide Ziele leben nachweislich länger als der Handler.
- *Die Schritte einer Operation tragen einen rohen Zeiger auf ihren Zustand,* den die Operation selbst besitzt.
- *Rückverweise sind `weak_ptr`:* vom Peer, vom Stream, vom Platz und von der Leseoperation einer Pipe auf ihre Sitzung bzw. Pipe, und vom Server auf seine Sitzungen. Sie halten nichts am Leben und bilden deshalb keine Zyklen.

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Objekt][Wer es am Leben hält][Wo],
    [`client_impl`], [`client`; jede Coroutine und jedes `dispatch` des Clients (`self`, `shared_from_this()`); jeder Aufruf über das Ziel in seiner Anfrage], [`client.h`, `call.h`],
    [`server_impl`], [`server`; die Annahmeschleife, `async_stop` und der Completion Handler jeder Sitzung], [`server.cpp`],
    [`session`], [Ihre Coroutine `run` und deren Completion Handler; beim Client `client_impl::session_`; jede Coroutine eines eingehenden Aufrufs; ein Aufruf, solange er auf ihre Antwort wartet. Server, Peer, Platz und Stream halten nur einen `weak_ptr`.], [`session.cpp`],
    [`connection`], [Die Sitzung (`conn_`) und jedes laufende Schreiben (`shared_from_this()`)], [`connection.cpp`],
    [Handler-Tabelle], [Jede Sitzung der Seite, als `shared_ptr<const handler_table>`], [`handler.h`],
    [Zustand eines Aufrufs (`call_state` mit `pending_call`)], [Die Operation (`state_ptr`), vom Start bis kurz vor dem Aufruf des Handlers. Die Sitzung kennt den `pending_call` nur per Adresse.], [`call.h`],
    [`stream_state`], [`stream<T>`, jede laufende `async_next` und, solange der Stream eingetragen ist, die Sitzung (`outgoing_call::owner`)], [`stream_state.h`],
    [`incoming_call`], [Die Coroutine `serve_request` und ihr Completion Handler; bei einer Benachrichtigung `serve_notification`], [`session.cpp`],
    [Platz eines Aufrufs], [Der `incoming_call`; bei einer Anfrage danach ihre Antwort in der Schreib-Queue (`keep_alive`)], [`session.cpp`],
    [Zone einer eingegangenen Nachricht], [Ihr `object_handle`: im `incoming_call`, im `pending_call` bis `finish`, in einem `stream_item` bis `async_next` umgewandelt hat], [`session.h`, `call.h`],
    [Argumente einer Anfrage], [Das Tupel im Frame von `invoke` bzw. `invoke_stream`], [`handler.h`],
    [Ausgehende Nachricht], [Die Schreib-Queue der Verbindung, bis sie geschrieben oder verworfen ist], [`connection.cpp`],
    [`pipe_state`], [Beide `pipe_stream`. Ihre wartenden Operationen hält sie selbst.], [`pipe.cpp`],
  ),
  caption: [Wer was am Leben hält.],
) <tab-lebensdauer>

== Coroutinen und ihre Parameter <kap-lebensdauer-coroutinen>

Die Parameter einer Coroutine werden in ihren Frame kopiert. Für Werte ist das gut: Die Kopie lebt so lange wie der Frame. Für Referenzen und Zeiger ist es eine Falle, denn kopiert wird nur die Referenz. Das Objekt kann zerstört sein, wenn die Coroutine nach einem `co_await` weiterläuft.

```cpp
// Gefährlich: Was passiert, wenn der Aufrufer sein `text` zerstört, bevor send fertig ist?
boost::asio::awaitable<void> send(const std::string &text);
// Sicher: Die Kopie liegt im Frame.
boost::asio::awaitable<void> send(std::string text);
```

Dasselbe gilt für `this`. Eine nicht statische Methode als Coroutine hat `this` im Frame, ohne Besitz. Deshalb sind die Coroutinen von `session`, `client_impl` und `server_impl` statisch und nehmen `std::shared_ptr<…> self` per Wert: `session::run`, `serve_request`, `watch_drain`, `await_credit`, `client_impl::connect` und `reconnect`, `server_impl::accept` und `stop_gracefully` (@kap-architektur-pimpl).

clang-tidy setzt die Regel durch: `cppcoreguidelines-avoid-reference-coroutine-parameters` ist eingeschaltet. Jede Ausnahme trägt ein `NOLINT` mit einem Kommentar, der sagt, warum das Objekt länger lebt als die Coroutine:

- `run` in `kv_client.cpp`, `worker` im Stresstest von `kv_store` und `worker` und `run` im Benchmark: Client, Speicher und Argumente leben in einer Funktion, die den `io_context` bis zum Ende laufen lässt.
- Handler, die `remote::context &` nehmen und ein Awaitable zurückgeben: Der Kontext gehört zum Aufruf und bleibt gültig, bis das Awaitable fertig ist (Test „the context stays valid while an asynchronous handler waits“).
- Ein Generator im Test der Streams, `split(const std::string &text)`: Der Text gehört zum Aufruf und lebt, bis der Generator fertig ist.

=== Fangende Lambdas als Coroutinen

Ein Lambda, das selbst eine Coroutine ist, hat eine eigene Falle: Seine Captures liegen im Lambda-Objekt, nicht im Frame. Stirbt das Lambda-Objekt, bevor die Coroutine fertig ist, zeigen alle Captures ins Leere. Die Prüfung `cppcoreguidelines-avoid-capturing-lambda-coroutines` ist in `.clang-tidy` abgeschaltet. Die Bibliothek selbst enthält keine fangende Lambda-Coroutine, das Beispiel und die Tests enthalten 34. Jede folgt einem von vier Mustern, bei denen das Lambda-Objekt seine Coroutine überlebt:

- *Als Funktionsobjekt an `co_spawn`* (elfmal: die vier Operationen von `kv_store`, zwei Stellen in dessen Test, fünf in den Tests der Bibliothek). `co_spawn(strand_, lambda, use_awaitable)` hält das Objekt am Leben, bis die Coroutine fertig ist (@kap-nebenlaeufigkeit-kvstore).
- *In der Handler-Tabelle* (viermal, nur in den Tests). Ein Handler liegt in der Tabelle und wird dort ohne Kopie aufgerufen; dasselbe gilt für ein Lambda, das ein Handler als Kopie fängt und aufruft (`take_time` in `test_retry.cpp`). Die Sitzung hält die Tabelle, und `serve_request` hält die Sitzung, bis der Handler fertig ist. Die Handler des Beispiels in `kv_server.cpp` sind keine Coroutinen: Sie geben nur das `awaitable` zurück, das `kv_store` liefert.
- *Sofort aufgerufen* (18-mal in den Tests), etwa `f.run([&]() -> awaitable<T> { … }())`. Das Lambda ist ein temporäres Objekt, das bis zum Ende des vollständigen Ausdrucks lebt, und `run` lässt den `io_context` laufen, bis die Coroutine fertig ist, also innerhalb dieses Ausdrucks. Dreimal steht ein solches Lambda in einem `co_await`-Ausdruck einer anderen Coroutine; dort lebt das temporäre Objekt in deren Frame, bis das `co_await` fertig ist.
- *Als benannte lokale Variable* (einmal, `call_delay`), die erst am Ende des Tests stirbt, lange nachdem `run` ihre Coroutinen abgeschlossen hat.

Wie dünn das Eis ist, zeigt Commit 2f15948. Der Test „calls skip message IDs that are still in use“ rief eine fangende Lambda-Coroutine sofort auf, wartete auf ihre Coroutine aber erst eine Anweisung später. Das temporäre Lambda war da schon zerstört, die Coroutine griff über seine Captures auf den Client zu, und der Test stürzte ab, aber nur im Release-Build mit GCC. Seitdem nimmt das Lambda den Client als Parameter: „A coroutine keeps its parameters, but not the lambda that it was called on.“

#vorsicht[Wer die Prüfung abschaltet, muss die Regel selbst kennen. Ein `co_spawn(ex, [&]() -> awaitable<void> { … }(), detached)` ist gefährlich: Hier wird das Lambda aufgerufen, bevor `co_spawn` es sieht, und das temporäre Lambda-Objekt stirbt am Ende der Zeile, lange bevor die Coroutine fertig ist. Sicher ist, was eine Coroutine braucht, als Parameter zu übergeben.]

== Wenn der Nutzer seinen Griff zerstört

Was passiert, wenn ein `client` zerstört wird, während ein Aufruf wartet?

#figure(
  sequenz(
    (([Nutzer], farbe.nutzer), ([`client`], farbe.client), ([Strand: `client_impl`], farbe.client), ([`session::run`], farbe.sitzung), ([Aufruf], farbe.client)),
    (
      (4, 4, [wartet; hält `client_impl`, Sitzung], farbe.client),
      (3, 3, [wartet auf Daten, hält `self`], farbe.sitzung),
      (0, 1, [`~client()`]),
      (1, 2, [`close()`: `dispatch`, hält `self`]),
      (1, 1, [`impl_` freigegeben, Griff tot], farbe.nutzer),
      (2, 2, [kein Wiederverbinden; Sitzung zu, `session_` leer], farbe.client),
      (2, 3, [Lesen endet: `operation_aborted`]),
      (3, 4, [`fail_pending_calls`: `complete()`]),
      (3, 3, [`run` endet, gibt `self` ab], farbe.sitzung),
      (4, 0, [`finish`: Zustand frei, Handler mit `operation_aborted`]),
      (none, none, [letzter `shared_ptr` weg: Sitzung, Verbindung, `client_impl` zerstört]),
    ),
    breite: 2.8,
  ),
  caption: [Der Client wird zerstört, während ein Aufruf wartet. Niemand greift auf ein zerstörtes Objekt zu, weil jeder Beteiligte hält, was er noch braucht: `close()` den `client_impl`, die Leseschleife die Sitzung, der Aufruf beides.],
) <abb-zerstoeren>

Der Destruktor blockiert nicht. Er bittet um das Schließen und kehrt zurück. `close()` beendet auf dem Strand das Wiederverbinden, bricht die Aufrufe ab, die auf eine Wiederholung warten, und schließt die Sitzung (#ort("src/client.cpp", "void client_impl::close() {")). Der wartende Aufruf hält über das Ziel seiner Anfrage den `client_impl` und, solange er auf eine Antwort wartet, die Sitzung; beides gibt er frei, bevor er seinen Handler aufruft. Die Implementierung stirbt erst, wenn der letzte von ihnen fertig ist. Beim Server ist es genauso, mit `stop()` statt `close()`: Er hält seine Sitzungen ohnehin nur als `weak_ptr`, und jede Sitzung lebt, bis ihre Leseschleife geendet hat.

Eine Voraussetzung bleibt: Der `io_context` muss weiterlaufen, damit die Coroutinen ihr Ende erreichen. Wird der `io_context` selbst zerstört, zerstört er alle Handler in seiner Warteschlange und alle wartenden Operationen, mit ihnen die Frames der Coroutinen und die `shared_ptr` darin. Auch das ist sicher; es läuft dann nur kein Code mehr. Die Test-Fixture deklariert den `io_context` deshalb als erstes Mitglied: Mitglieder werden in umgekehrter Reihenfolge der Deklaration zerstört, der `io_context` also zuletzt, nach Client, Server und Thread-Pool (#ort("tests/test_client_server.cpp", "asio::thread_pool pool{2};")). Andersherum riefen die Destruktoren von Client und Server `dispatch` auf einem Executor auf, dessen `io_context` schon zerstört ist.

== Der Speicher von msgpack <kap-lebensdauer-msgpack>

`msgpack::object` ist eine Sicht ohne Besitz. Alles, worauf es zeigt, liegt in der Zone seines `object_handle` oder im Lesepuffer, den diese Zone festhält (@kap-verbindung-referenzen). Dasselbe gilt für jeden `std::string_view`, den `parse_message` aus einer Nachricht schneidet, etwa den Namen der Methode. Daraus folgen drei Stellen im Code.

*Eingehende Aufrufe.* `session::dispatch` übergibt das Handle der Nachricht dem `incoming_call`, der es als Mitglied `message` hält, neben den Sichten `method` und `params`, die hineinzeigen:

#auszug("include/remote/detail/session.h", "    const std::weak_ptr<session> owner;", bis: "    std::optional<boost::asio::steady_timer> credit_signal;", markiert: ("const msgpack::object_handle message;",))

Das Verschieben des Handles verschiebt nur den Zeiger auf die Zone; die Zone selbst bleibt, wo sie ist, und die Sichten bleiben gültig. Der Kommentar in `dispatch` sagt genau das (#ort("src/session.cpp", "    // The views in the message refer to the zone of the handle. Moving the handle moves only the")). Die Argumente werden umgewandelt, bevor der Handler läuft (@kap-server-typloeschung). Die Zone lebt mit dem `incoming_call`, also bis der Handler fertig ist, und wird dann frei, auch wenn die Antwort noch in der Schreib-Queue wartet.

*Antworten und Elemente.* `on_response` legt das ganze Handle der Antwort im `pending_call` ab. `take_result` gibt ein neues Handle zurück, das aus dem Ergebnisobjekt und der *verschobenen* Zone der Antwort besteht (#ort("src/call.cpp", "msgpack::object_handle call_state::take_result() noexcept {")). `finish` wandelt das Ergebnis in den deklarierten Typ um und gibt das Handle frei, bevor es den Handler aufruft. Ein Element eines Streams reist ebenso als `stream_item` mit seinem Handle, bis `async_next` es umgewandelt hat.

*Namen.* `async_call` kopiert den Namen der Methode in die Anfrage. Der Kommentar dort nennt den Grund: Der Aufruf startet auf dem Strand, womöglich, wenn die Invocation und der String, auf den ihr Name zeigt, schon weg sind (#ort("include/remote/client.h", "    // The call starts on the strand, possibly after the invocation, and the string its method")).

#merke[Ein `msgpack::object` oder ein `string_view` aus einer Nachricht darf nie weiter reisen als das `object_handle` der Nachricht. Wer eine Sicht weitergibt, gibt das Handle mit oder kopiert, was er braucht.]

== Aufrufe, die die Sitzung per Adresse kennt

`calls_` enthält für jeden eigenen Aufruf einen `pending_call *` (@kap-sitzung-ausgehend). Der `pending_call` ist ein Mitglied des Zustands des Aufrufs, `call_state`, und der bewegt sich nie: Er ist weder kopierbar noch verschiebbar und wird einmal angelegt, mit dem Allocator des Handlers (@kap-lebensdauer-allocator). Die Adresse bleibt also gültig, solange der Zustand lebt. Es bleibt zu zeigen, dass der Zustand nie stirbt, solange die Tabelle auf ihn zeigt.

Auf dem gewöhnlichen Weg trägt sich der Aufruf aus, bevor sein Zustand frei wird: `on_response` löscht den Eintrag, wenn die Antwort kommt, `end_wait` gibt einen Aufruf ohne Antwort mit `abandon_call` auf, und `fail_pending_calls` leert die Tabelle am Ende der Verbindung. Der ungewöhnliche Weg ist der zerstörte `io_context`: Dann zerstört er den wartenden Schritt und mit ihm die Operation und den Zustand, ohne dass auf dem Strand noch etwas läuft. Dafür hat `call_state` einen Destruktor:

#auszug("src/call.cpp", "call_state::~call_state() {")

Weil niemand mehr den Strand betreibt, darf dieser Thread berühren, was dem Strand gehört. Die Sitzung lebt in diesem Moment noch, denn der wartende Zustand hält sie über `session_`. `end_call` entfernt den Eintrag dabei nicht, sondern setzt nur den Zeiger auf `nullptr`:

#auszug("src/session.cpp", "void session::end_call(const pending_call &call) noexcept {")

Das hat zwei Gründe, die beide im Code stehen. Die Nachrichten-ID bleibt reserviert, bis die späte Antwort kommt, damit sie nicht für die Antwort eines späteren Aufrufs mit derselben ID gehalten wird (Test „message IDs of abandoned calls are not reused before their responses arrive“). Und ohne Löschen kann hier keine Speicheranforderung scheitern, was in einem `noexcept`-Destruktor zählt. Der Vergleich `it->second.call == &call` schützt vor einem Aufruf, der nie richtig gestartet ist und noch die ID eines anderen trägt.

Ein `shared_ptr<pending_call>` in der Tabelle wäre ebenfalls sicher, kostete aber eine eigene Speicheranforderung je Aufruf, die nicht mit dem Allocator des Handlers erfolgte. Bei einem Stream liegt der `pending_call` im `stream_state`, und den hält die Sitzung für die Dauer des Eintrags über `outgoing_call::owner` am Leben (@kap-streams-leser).

== Eingehende Aufrufe und ihr Platz

Ein `incoming_call` gehört der Coroutine, die ihn bedient. `session::start` übergibt ihn bei einer Anfrage zusätzlich dem Completion Handler von `co_spawn`:

#auszug("src/session.cpp", "void session::start(std::shared_ptr<incoming_call> call) {", markiert: ("[call]",))

Der Grund steht im Kommentar: Der Cancellation Slot der Coroutine verweist auf das Signal im Aufruf. Hält der Completion Handler den Aufruf, lebt das Signal länger als die Coroutine, die an ihm hängt. Scheitert `co_spawn` aus Speichermangel, trägt `start` den Aufruf wieder aus, denn ohne Coroutine täte es niemand, und kein späteres `remote.cancel` darf einen Aufruf treffen, den es nicht mehr gibt.

Der Kontext ist ein Mitglied des `incoming_call` und lebt mindestens so lange, wie `serve_request` auf den Handler wartet. Zugesagt ist: bis der Handler zurückkehrt oder sein Awaitable fertig ist. Ein Handler darf `remote::context &` deshalb auch als Coroutine per Referenz nehmen. Einen `peer`, den er aus dem Kontext holt, darf er dagegen behalten (@kap-peer-lebensdauer).

=== Der Platz überlebt den Handler

Jeder eingehende Aufruf belegt einen von `max_in_flight` Plätzen (@kap-sitzung-gegendruck). Gezählt werden die Plätze in `in_flight_`, zurückgegeben wird ein Platz aber nicht von Hand, sondern von einem Objekt: einem `std::shared_ptr<void>`, der auf nichts zeigt und dessen Löscher den Zähler senkt. Der Konstruktor des `incoming_call` belegt ihn:

#auszug("src/session.cpp", "incoming_call::incoming_call(session &owner_session", markiert: ("owner_session.begin_in_flight();", "s->end_in_flight();"))

Bei einer Benachrichtigung wird der Platz mit dem `incoming_call` frei, also wenn ihr Handler fertig ist. Eine Anfrage reicht ihn an ihre Antwort weiter (@abb-lebensdauer-platz):

#auszug("src/session.cpp", "    // Even a cancelled request is answered", zeilen: 4)

#figure(
  sequenz(
    (([Leseschleife], farbe.sitzung), ([`serve_request`], farbe.sitzung), ([Schreib-Queue], farbe.transport)),
    (
      (0, 0, [Anfrage: `incoming_call`, Platz belegt], farbe.sitzung),
      (0, 1, [`co_spawn`: Coroutine hält den Aufruf]),
      (1, 1, [Handler läuft], farbe.nutzer),
      (1, 2, [Antwort, `keep_alive` = Platz]),
      (1, 1, [Coroutine endet: Anfrage, Zone, Argumente frei], farbe.sitzung),
      (2, 2, [geschrieben: Platz frei], farbe.transport),
      (2, 0, [Löscher: `end_in_flight()`, Leser geht weiter]),
    ),
    breite: 4.8,
  ),
  caption: [Der Platz eines eingehenden Aufrufs. Der Speicher der Anfrage ist frei, sobald der Handler fertig ist; der Platz bleibt belegt, bis die Antwort geschrieben ist.],
) <abb-lebensdauer-platz>

So trennt `remote` zwei Lebensdauern, die früher eine waren. Der Speicher der Anfrage (Zone, Argumente, Frame) wird frei, sobald der Handler fertig ist. Der Platz bleibt belegt, bis die Antwort geschrieben ist, denn erst dann ist die Arbeit an diesem Aufruf getan. Ein Gegenüber, das seine Antworten nicht liest, hält so höchstens `max_in_flight` Antworten in der Schreib-Queue fest, und dann hört diese Seite auf zu lesen (Test „a peer that does not read its responses stops the connection from reading“).

Der Löscher hält die Sitzung nur als `weak_ptr`. Eine Antwort kann geschrieben werden, nachdem die Sitzung schon zerstört ist, denn das laufende Schreiben hält die Verbindung, nicht die Sitzung. Dann gibt es niemanden mehr, dem der Platz zurückzugeben wäre. Scheitert schon das Anlegen des Platzes, ruft der `shared_ptr` den Löscher selbst auf, und der Platz ist wieder frei.

#entscheidung(
  [Der Platz als Token in der Antwort],
  lage: [Ein Aufruf soll seinen Platz behalten, bis seine Antwort geschrieben ist, sonst puffert ein Gegenüber, das nicht liest, beliebig viele Antworten. Der Speicher der Anfrage soll dagegen frei werden, sobald der Handler fertig ist.],
  optionen: [(a) Ein Zähler, den `serve_request` und der Abschluss des Schreibens von Hand pflegen. (b) Der `incoming_call` bleibt bis zum Schreiben am Leben. (c) Ein `shared_ptr<void>` mit Löscher, den die Antwort als `keep_alive` trägt.],
  wahl: [(c). Der Platz wird auf jedem Weg frei, auf dem die Antwort verschwindet: geschrieben, verworfen, weil die Verbindung schließt, oder mit der Verbindung zerstört. Die Anfrage hängt nicht daran (Commit f02b281).],
  beleg: [#ort("include/remote/detail/session.h", "    std::shared_ptr<void> place;"); Tests „connections handle at most max_in_flight calls at a time“ und „a peer that does not read its responses stops the connection from reading“.],
)

== Rückverweise als `weak_ptr`

Wo ein Objekt auf ein anderes zurückzeigt, das es nicht besitzen soll, benutzt `remote` einen `weak_ptr`. Jeder dieser Rückverweise verhindert einen Zyklus oder eine ungewollte Verlängerung.

- *Peer → Sitzung.* Ein Handler darf einen `peer` behalten, etwa um Abonnenten später zu benachrichtigen. Hielte der Peer die Sitzung, hielte er die Verbindung offen, solange irgendwer ihn aufbewahrt. So scheitern Aufrufe nach dem Schließen mit `not_connected`, und Benachrichtigungen fallen weg (Test „calls through a peer fail once its connection is closed“, @kap-peer-lebensdauer). Zwei Peers sind gleich, wenn ihre `weak_ptr` denselben Besitzer haben; das prüft `owner_before`, auch nachdem die Sitzung zerstört ist.
- *Stream → Sitzung.* Die Sitzung hält einen eingetragenen Stream, und ein Client hält seine Sitzung. Hielte der Stream seinen Client, wäre der Ring geschlossen. `stream_state::begin` nimmt das Ziel deshalb aus der Anfrage heraus, wenn es die Sitzung sucht, und merkt sich nur einen `weak_ptr` auf sie:

  #auszug("src/stream.cpp", "void stream_state::begin(const std::shared_ptr<stream_state> &self) noexcept {", markiert: ("std::exchange(request_.target, {})",))

  Ein Stream überlebt so seinen Client: Die Elemente, die schon da sind, lassen sich noch abholen, dann scheitert der Stream mit `operation_aborted` (Test „streams outlive their client“).
- *Platz → Sitzung.* Wie oben beschrieben: Die Antwort kann die Sitzung überleben.
- *Server → Sitzungen.* `server_impl::sessions_` hält `weak_ptr`, um alle Sitzungen schließen oder auslaufen lassen zu können, ohne sie am Leben zu halten. Der Schlüssel ist die Adresse der Sitzung; der Completion Handler von `run` hält die Sitzung, bis er ihren Eintrag gelöscht hat, damit keine neue Sitzung die Adresse vorher wiederverwenden kann (#ort("src/server.cpp", "        // The completion handler holds the session, so that no other session can take its")).
- *Abbruch einer Pipe-Operation → Pipe.* Der Handler, den eine Pipe in den Cancellation Slot einer wartenden Operation legt, kann die Pipe überleben und hält sie deshalb nur schwach (#ort("src/pipe.cpp", "    // Lets the caller cancel a waiting operation. The cancellation handler may outlive the")).

Ein Aufruf über einen Peer hält die Sitzung dagegen stark, aber nur, solange er auf seine Antwort wartet: `call_state::session_` wird auf dem Strand zurückgesetzt, sobald das Warten endet. Sein Ziel in der Anfrage ist der `weak_ptr` des Peers.

== Handler und Argumente

- *Handler.* Seit 0.4.0 liegt jeder Handler direkt in einer `unique_function` in der Handler-Tabelle, ohne `std::function` und ohne `shared_ptr` (@kap-server-typloeschung). Die Tabelle ist unveränderlich und gehört allen Sitzungen ihrer Seite gemeinsam; jede Sitzung hält sie über einen `shared_ptr<const handler_table>`. Deshalb darf `invoke` den Handler über einen rohen Zeiger aufrufen: Die Sitzung, in deren Coroutine der Aufruf läuft, hält die Tabelle, auch wenn der Server inzwischen zerstört ist. Der Kommentar über `invoke` hält fest, dass `handler` in eine `handler_table` zeigt, die sich nicht mehr ändert, sobald Verbindungen sie benutzen, und die jeden Aufruf überlebt (#ort("include/remote/detail/handler.h", "// `handler` points into a handler_table, which does not change once connections use it and")).
- *Argumente.* `invoke` nimmt das Tupel der Argumente per Wert, es liegt also in seinem Frame. Ein asynchroner Handler mit `const std::string &key` bindet seine Referenz an ein Element dieses Tupels, und das lebt über jedes `co_await` des Handlers hinweg. Bei einer Stream-Prozedur hält `invoke_stream` die Argumente in seinem Frame, bis der Generator fertig ist, denn der Generator darf auf sie verweisen.
- *Captures des Nutzers.* Fängt ein Handler selbst etwas per Referenz, etwa `[&store]` in `kv_server.cpp`, ist das Sache des Nutzers. Im Beispiel lebt `store` in `main` und damit länger als der `io_context`.

== Ausgehende Nachrichten

Eine ausgehende Nachricht besteht aus zwei Puffern, die nacheinander geschrieben werden, ohne in einen Puffer kopiert zu werden (@kap-verbindung-senden):

#auszug("include/remote/detail/protocol.h", "struct outgoing_message {", davor: 7)

Die Nachricht bleibt in der Schreib-Queue der Verbindung, bis ihr Schreiben fertig ist; so lange leben die Puffer, auf die das sammelnde Schreiben zeigt. `shared_payload` teilen sich die Versuche eines Aufrufs, der erneut gesendet werden darf: Jeder Versuch bekommt einen neuen Kopf mit neuer Nachrichten-ID, die Argumente bleiben ein einziger Puffer (@kap-client-wiederholen). `keep_alive` trägt bei einer Antwort den Platz ihres Aufrufs. Der Handler des Schreibens fängt `shared_from_this()`, damit die Verbindung nicht stirbt, solange ein Schreiben läuft, auch wenn sonst niemand sie mehr hält. Scheitert das Schreiben, leert die Verbindung ihre Queue; mit den Nachrichten werden ihre Plätze frei.

== Der Allocator des Completion Handlers <kap-lebensdauer-allocator>

Seit 0.4.0 ist ein Aufruf keine Coroutine mehr, sondern eine mit `async_compose` gebaute Operation (@kap-client-op, @kap-grundlagen-compose). Sie respektiert, was ihrem Completion Handler zugeordnet ist, auch den Allocator. Ihren Zustand legt sie mit ihm an; hat der Handler keinen, nimmt sie wie Asio für seine eigenen Operationen den `recycling_allocator`:

#auszug("include/remote/detail/strand_op.h", "state_ptr<State> make_state(const Allocator &allocator, const Executor &executor, Args &&...args) {", davor: 4)

`allocated_state` merkt sich den Allocator, damit `destroy()` den Zustand mit demselben Allocator freigeben kann. Es kopiert ihn dafür, denn das Zerstören des Zustands zerstört auch das Mitglied `alloc_`:

#auszug("include/remote/detail/strand_op.h", "    void destroy() noexcept override {", zeilen: 5)

Asios Regel für zusammengesetzte Operationen verlangt, dass dieser Speicher frei ist, bevor der Handler läuft. Dann kann der Handler denselben Speicher sofort für die nächste Operation wiederverwenden; so kann etwa ein Allocator mit einem einzigen vorgehaltenen Block eine ganze Kette von Aufrufen bedienen. `finish` hält sich daran:

#auszug("include/remote/detail/call.h", "    void finish(Self &self) {", bis: "            self.complete(error);", markiert: ("state_.reset();",))

Bei einem Ergebnis nimmt `finish` erst das Handle der Antwort aus dem Zustand, gibt den Zustand frei, wandelt dann um und ruft den Handler; `async_next` geht ebenso vor. Auch die Wartevorgänge auf dem Strand fallen unter den Allocator: Ein `strand_step` gibt den Allocator des Handlers als seinen eigenen aus, sodass Asio auch das Warten auf den Timer mit ihm anlegt (#ort("include/remote/detail/strand_op.h", "    using allocator_type = boost::asio::associated_allocator_t<Self>;")).

Der Test „calls allocate with the allocator associated with their completion handler“ bindet einen zählenden Allocator an den Handler und prüft zweierlei, für einen Aufruf mit Antwort und für einen, der sofort scheitert: Genau eine Anforderung des Allocators hält einen Aufrufzustand, und wenn der Handler läuft, ist nichts mehr davon belegt.

`allocated_state` hat noch eine zweite Aufgabe: Es hält mit einem `executor_work_guard` Arbeit auf dem Executor des Handlers, solange die Operation läuft. Sonst könnte ein `io_context`, den nur der Aufrufer benutzt, mangels Arbeit zurückkehren, während der Aufruf noch auf dem Strand wartet. Wie dieser Schutz am Ende einer Operation eine Lücke hatte, zeigt der Wettlauf aus 237cb58 in @kap-nebenlaeufigkeit.

#entscheidung(
  [Der Zustand eines Aufrufs mit dem Allocator seines Handlers],
  lage: [Jeder Aufruf braucht Zustand: Anfrage, Timer, Ergebnis. Bis 0.3.0 war ein Aufruf eine Coroutine, deren Frame Asio unabhängig vom Handler anlegte.],
  optionen: [(a) Weiter eine Coroutine mit `co_spawn`. (b) Der Zustand mit `new` oder `make_shared`. (c) Eine Operation mit `async_compose`, deren Zustand der Allocator des Handlers anlegt und vor dem Handler wieder freigibt.],
  wahl: [(c). Der Aufrufer bestimmt, woher der Speicher eines Aufrufs kommt, wie bei jeder Operation von Asio; ohne eigenen Allocator wird der Speicher wiederverwendet. Die Operation endet außerdem auf dem Executor des Handlers und unterstützt seinen Cancellation Slot (Commit d5b8258).],
  beleg: [Test „calls allocate with the allocator associated with their completion handler“; #ort("include/remote/detail/strand_op.h", "class allocated_state final : public State {").],
)

== Der Zyklus der Pipe

Ein Socket gibt seine wartenden Operationen dem `io_context`, der sie beim Herunterfahren zerstört. Die In-Memory-Pipe hält sie selbst, im gemeinsamen `pipe_state` ihrer beiden Enden (@kap-verbindung-pipe). Das ergab einen Ring, den nichts brach:

#figure(
  diagram(
    spacing: (14mm, 12mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0.5), align(center)[`pipe_service` \ #klein[Dienst des \ Execution Context]], fill: hell(farbe.nutzer), stroke: 0.6pt + farbe.nutzer, name: <sv>, width: 25mm),
    node((1, 0), align(center)[`pipe_state` \ #klein[beider Enden]], fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, name: <ps>, width: 24mm),
    node((2, 0), align(center)[wartende Lese- \ operation mit Handler], fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, name: <op>, width: 29mm),
    node((3, 0), align(center)[Frame von \ `session::run`], fill: hell(farbe.sitzung), stroke: 0.6pt + farbe.sitzung, name: <fr>, width: 25mm),
    node((3, 1), align(center)[`session`], fill: hell(farbe.sitzung), stroke: 0.6pt + farbe.sitzung, name: <se>, width: 25mm),
    node((2, 1), align(center)[`connection`], fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, name: <co>, width: 29mm),
    node((1, 1), align(center)[`pipe_stream` \ #klein[im `any_stream`]], fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, name: <st>, width: 24mm),
    edge(<ps>, <op>, "-|>", klein[hält], label-side: left),
    edge(<op>, <fr>, "-|>", klein[setzt fort], label-side: left),
    edge(<fr>, <se>, "-|>", klein[`self`], label-side: left),
    edge(<se>, <co>, "-|>", klein[`conn_`], label-side: left),
    edge(<co>, <st>, "-|>", klein[Strom], label-side: left),
    edge(<st>, <ps>, "-|>", klein[`state_`], label-side: left),
    edge(<sv>, <ps>, "-", stroke: (paint: farbe.nutzer, dash: "dashed"), klein[kennt], label-side: left),
    edge(<sv>, <op>, "-|>", bend: 38deg, stroke: (paint: farbe.fehler, dash: "dashed", thickness: 0.8pt), klein[`shutdown()`: `abandon()` zerstört sie], label-side: left),
  ),
  caption: [Der Ring aus 594f396. Die Pipe hält die wartende Leseoperation, deren Handler die Coroutine der Sitzung fortsetzt, die über die Verbindung den Strom und damit die Pipe hält. Der `pipe_service` kennt alle Pipes seines Execution Context und zerstört beim Herunterfahren ihre wartenden Operationen.],
) <abb-pipe-zyklus>

Wurde der `io_context` zerstört, während die Leseschleife einer Sitzung auf eine Pipe wartete, gab es keinen Handler in seiner Warteschlange, den er hätte zerstören können: Die Operation lag in der Pipe. Der Ring blieb bestehen, und alles darin war verloren. LeakSanitizer meldete das Leck unter Linux; Apple clang hat keinen LeakSanitizer, also bemerkten die Builds unter macOS nichts.

Seitdem meldet sich jeder `pipe_state` bei einem Dienst seines Execution Context an, dem `pipe_service`, wie Asio es für seine eigenen I/O-Objekte macht. Fährt der Execution Context herunter, ruft er `shutdown()` des Dienstes auf:

#auszug("src/pipe.cpp", "void pipe_service::shutdown() {")

Zwei Feinheiten stehen in den Kommentaren. Der Dienst sammelt die Pipes erst und gibt sie nach dem Entsperren auf, denn das Aufgeben kann Pipes zerstören, die sich dann selbst abmelden und dafür denselben Mutex sperren. Und `abandon()` zerstört die wartenden Operationen ebenso erst nach dem Entsperren, denn das Zerstören eines Handlers kann ein Ende der Pipe schließen, was den Zustand sperrt (#ort("src/pipe.cpp", "    void abandon() {")). Die Handler werden dabei nicht aufgerufen: Der Execution Context könnte sie nicht mehr ausführen. Operationen, die danach starten, scheitern sofort mit `operation_aborted`. Der Test „operations that wait on a pipe are destroyed with the execution context“ baut den Ring mit zwei Coroutinen nach, die je das Ende besitzen, von dem sie lesen, und prüft über `weak_ptr`, dass beide Enden nach dem Zerstören des `io_context` weg sind.

#merke[Wer wartende Operationen selbst aufbewahrt, statt sie dem Execution Context zu überlassen, muss sie beim Herunterfahren auch selbst zerstören. Sonst hält eine Operation, die ihr eigenes I/O-Objekt besitzt, sich und es für immer am Leben.]

== Speicher je Verbindung

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Posten][Größe und Schranke],
    [Lesepuffer], [Mindestens 64 KiB; wächst bis etwa `max_message_size` plus einen Lesevorgang. Puffer, auf die große Werte laufender Aufrufe zeigen, kommen hinzu (@kap-verbindung-referenzen).],
    [Zonen eingegangener Nachrichten], [Je Nachricht etwa 24 Bytes je Element plus kopierte kleine Werte; `max_elements` begrenzt, was msgpack vorab anfordert (@kap-verbindung-grenzen).],
    [Eingehende Aufrufe], [Höchstens `max_in_flight` (1024): Frame, Zone und Argumente, solange der Handler läuft, danach nur noch der Platz in der Antwort.],
    [Antworten in der Schreib-Queue], [Höchstens `max_in_flight`, denn jede hält den Platz ihres Aufrufs, bis sie geschrieben ist.],
    [Ablehnungen mit `overloaded` oder `shutting_down`], [Höchstens `max_queued_refusals` (65 536) ungeschrieben, je rund 130 Bytes; wer mehr erzwingen würde, verliert die Verbindung (@kap-sitzung-ablehnungen).],
    [Eigene Aufrufe und Benachrichtigungen], [So viele, wie der Nutzer startet. Benachrichtigungen haben keine Antwort und deshalb keine Schranke.],
    [Elemente eines Streams], [Beim Leser höchstens `stream_window` (16) nicht abgeholte Elemente (@kap-streams-kredit); beim Schreiber höchstens sein eigenes `stream_window` ungeschriebene, gleich wie viel Kredit der Leser gewährt (@kap-streams-schreibfenster). Bis nach 0.4.0 begrenzte beim Schreiber nur der Kredit (F41).],
    [Puffer je Nachricht], [Kopf und Nutzlast sind je ein `msgpack::sbuffer`: ein Kopf mit 32 Bytes plus Name oder Text, ein Wert mit 64 Bytes, der bei Bedarf wächst, ein ausgelassener Teil leer. Dazu kommen 80 Bytes für den Eintrag in der Queue. Bis 0.4.0 reservierte jeder Puffer die 8 KiB, die msgpack-cxx 7.0.0 voreinstellt (`MSGPACK_SBUFFER_INIT_SIZE`), auch für einen Kopf von wenigen Bytes oder eine leere Nutzlast (F35).],
  ),
  caption: [Was eine Verbindung an Speicher belegt.],
) <tab-speicher>

Bis 0.3.0 waren eingehende Aufrufe und ihre Antworten die wichtigste offene Grenze: Ein Client, der schneller Anfragen schickte, als er Antworten las, ließ den Server ohne Schranke puffern. Seit 0.4.0 begrenzen die Plätze beides (@kap-sitzung-gegendruck). Eine Lücke blieb, die aus dem Schutz vor Verklemmungen folgt: Solange diese Seite auf Antworten ihrer eigenen Aufrufe oder auf Kredit für einen Stream wartet, liest sie weiter und lehnt jeden Aufruf über der Grenze mit einer kleinen Fehlerantwort ab. Diese Ablehnungen halten keinen Platz und landen in der Schreib-Queue, auch wenn das Gegenüber nichts liest. In 0.4.0 war ihre Zahl nicht begrenzt, und weil jede Nachricht zwei `sbuffer` mit je 8 KiB belegte, kostete eine Ablehnung rund 16 KiB, während die Anfrage, die sie auslöste, nur einige Bytes lang sein musste (F34, F35). Seither kostet eine Ablehnung rund 130 Bytes, und mehr als `max_queued_refusals` schließen die Verbindung: Das volle Budget belegt rund 8 MiB. Einen ähnlichen Fall bei Streams, deren Leser mehr Kredit gewährt, als er liest, begrenzt seither das Fenster für das Schreiben (F41, @kap-streams-schreibfenster). Welche Grenzen sonst bleiben, beschreibt @kap-ausblick.

#fragen(
  [Warum nehmen die Coroutinen `std::shared_ptr<…> self` per Wert, und warum darf ein asynchroner Handler trotzdem `remote::context &` per Referenz nehmen?],
  [Was passiert Schritt für Schritt, wenn ein `client` zerstört wird, während ein Aufruf wartet?],
  [Warum ist der rohe Zeiger auf `pending_call` in `calls_` sicher, auch wenn der `io_context` zerstört wird, während der Aufruf wartet?],
  [Warum wandert der Platz eines eingehenden Aufrufs in seine Antwort, und welche zwei Lebensdauern trennt das?],
  [Warum halten Peer und Stream ihre Sitzung nur als `weak_ptr`, und welcher Zyklus entstünde sonst bei einem Stream?],
  [Mit welchem Allocator legt ein Aufruf seinen Zustand an, und warum gibt `finish` ihn frei, bevor der Handler läuft?],
  [Welcher Ring hielt eine Pipe und ihre Sitzung am Leben, warum fand ihn nur der Build unter Linux, und wie bricht ihn der `pipe_service`?],
  [Welche Teile des Speichers einer Verbindung sind seit 0.4.0 begrenzt, und welche nicht?],
)
