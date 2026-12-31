#import "../../vorlage.typ": *

= Der Client und seine Aufrufe <kap-client>

Der Client verbindet sich mit einem Server, schickt Aufrufe und liefert ihre Ergebnisse dort ab, wo der Aufrufer sie haben will. Einen Teil dessen, was er bis Version 0.3.0 selbst erledigte, hat er an die Sitzung abgegeben: Sie vergibt die Nachrichten-IDs, trägt wartende Aufrufe ein und ordnet ihnen die Antworten zu, auf Client und Server mit demselben Code (@kap-sitzung). Dem Client bleibt, was nur er hat:

- *Verbindungen auf- und abbauen.* `client_impl` verbindet sich, ersetzt Verbindungen und verbindet sich auf Wunsch neu, wenn eine Verbindung abbricht (`client.h`, `client.cpp`).
- *Der Aufruf als Operation.* `async_call` ist eine mit `async_compose` zusammengesetzte Operation. Ihr Zustand heißt `call_state` (`detail/call.h`, `call.cpp`). Sie läuft auf zwei Executoren; die Schritte dazwischen stehen in `detail/strand_op.h`.
- *Wiederholen.* Ein Aufruf, der scheitert, darf unter Bedingungen erneut gesendet werden, nach einer Wartezeit, die `retry_policy` berechnet (`detail/retry.h`, `retry.cpp`).

Geblieben ist ein Trick aus der ersten Version: Jeder wartende Aufruf wartet auf einen Timer.

== Der Zustand <kap-client-zustand>

#auszug("include/remote/client.h", "    const boost::asio::any_io_executor executor_;", bis: "    std::unordered_set<call_state *> retrying_;")

#figure(
  table(
    columns: (auto, 1fr, auto),
    table.header[Mitglied][Inhalt][Geschützt durch],
    [`executor_`], [Der Executor, den der Nutzer übergab. Nur für `get_executor()`.], [unveränderlich],
    [`strand_`], [Der Strand des Clients. Auf ihm laufen seine Sitzungen, das Verbinden und die Schritte der Aufrufe, die an ihn gehen.], [unveränderlich],
    [`options_`, `retries_`], [Die Einstellungen und die Politik für Wiederholungen, die daraus folgt.], [unveränderlich],
    [`handlers_`, `shared_handlers_`], [Die Prozeduren, die der Client selbst anbietet: bis zur ersten Verbindung veränderlich, dann eingefroren und von allen Sitzungen geteilt.], [`handlers_mutex_`, bis sie eingefroren sind],
    [`session_`], [Die Sitzung der aktuellen Verbindung oder leer.], [Strand],
    [`generation_`, `reconnecting_`], [Zähler und Abbruchsignal für das Wiederverbinden.], [Strand],
    [`closes_`, `retrying_`], [Wie oft `close()` lief; die Aufrufe, die vor dem erneuten Senden warten.], [Strand],
  ),
  caption: [Der Zustand von `client_impl`.],
)

Fast alles Veränderliche liegt auf dem Strand und braucht keinen Lock. Einen Zähler für Nachrichten-IDs gibt es im Client nicht mehr: Die Sitzung vergibt die ID auf ihrem Strand, wenn sie den Aufruf einträgt, und überspringt dabei IDs, die noch belegt sind (@kap-sitzung-ausgehend). Einen Mutex braucht nur die Tabelle der eigenen Prozeduren. `add_procedure` läuft auf dem Thread des Aufrufers, nicht auf dem Strand, und `async_connect` oder `attach` friert die Tabelle womöglich auf einem anderen Thread ein (@kap-client-prozeduren).

@abb-client-objekte zeigt, wie ein laufender Aufruf mit dem Client und seiner Sitzung zusammenhängt.

#figure(
  diagram(
    spacing: (20mm, 10mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`client`* \ #klein[Griff des Nutzers]], name: <cl>, fill: hell(farbe.nutzer), width: 32mm),
    node((0, 1), align(center)[*`client_impl`* \ #klein[Strand, `session_`, `retrying_`]], name: <ci>, fill: hell(farbe.client), width: 32mm),
    node((0, 2.6), align(center)[*`session`* \ #klein[`calls_`: msgid → `pending_call*`]], name: <se>, fill: hell(farbe.sitzung), width: 36mm),
    node((0, 3.6), align(center)[*`connection`*], name: <co>, fill: hell(farbe.transport), width: 32mm),
    node((1, 0), align(center)[Operation von `async_compose` \ #klein[Completion Handler, `call_op`]], name: <op>, fill: hell(farbe.nutzer), width: 42mm),
    node((1, 1.8), align(center)[*`call_state`* \ #klein[`call_request`, `pending_call` \ mit dem Timer `signal`]], name: <cs>, fill: hell(farbe.client), width: 42mm),
    edge(<cl>, <ci>, "-|>", klein[`impl_`], label-side: right),
    edge(<ci>, <se>, "-|>", klein[`session_`], label-side: right),
    edge(<se>, <co>, "-|>", klein[`conn_`], label-side: right),
    edge(<op>, <cs>, "-|>", klein[`state_`, mit dem Allocator \ des Handlers], label-side: left),
    edge(<cs>, <ci>, "-|>", klein[`request_.target`], label-side: right, label-pos: 0.42),
    edge(<ci>, <cs>, "--|>", bend: 25deg, klein[`retrying_`], label-side: left),
    edge(<cs>, <se>, "-|>", klein[`session_`], label-side: right, label-pos: 0.5),
    edge(<se>, <cs>, "--|>", bend: -25deg, klein[`pending_call*`], label-side: right),
  ),
  caption: [Ein laufender Aufruf. Durchgezogene Pfeile besitzen (`shared_ptr` oder `state_ptr`), gestrichelte sind rohe Zeiger. Die Operation besitzt ihren Zustand; Sitzung und Client kennen ihn nur, solange er bei ihnen eingetragen ist. `call_state` hält die Sitzung (`session_`) nur, solange ein Versuch wartet.],
) <abb-client-objekte>

== Verbinden und Verbindungen ersetzen

`async_connect` friert die Prozeduren des Clients ein und startet die Coroutine `connect` mit `co_spawn` auf dem Strand. Sie öffnet einen Bytestrom und macht ihn zur Verbindung des Clients:

#auszug("src/client.cpp", "boost::asio::awaitable<void> client_impl::connect(std::shared_ptr<client_impl> self, connect_target target) {")

#auszug("src/client.cpp", "boost::asio::awaitable<any_stream> client_impl::open(boost::asio::any_io_executor strand, connect_target target) {", markiert: ("async_resolve", "disable_nagle(socket);"))

Das Ziel ist ein `connect_target`, eine `std::variant` aus einem Endpunkt und einem Paar aus Hostname und Dienst. Einen Hostnamen löst `open` zuerst auf und versucht dann die Endpunkte der Reihe nach, bis einer die Verbindung annimmt. Bevor der Socket als `any_stream` die Coroutine verlässt, schaltet `disable_nagle` den Nagle-Algorithmus ab (`TCP_NODELAY`): Anfragen und Antworten sind klein, und es kommt auf Latenz an. Die Verbindung selbst kennt seit 0.4.0 nur noch einen beliebigen Bytestrom (@kap-verbindung-strom) und kann diese Option nicht mehr setzen. Das tut deshalb, wer den TCP-Socket anlegt: der Client hier, der Server beim Annehmen (@kap-server-annehmen).

Jede neue Verbindung, ob von `connect`, vom Wiederverbinden oder von `attach`, geht durch `replace_session`:

#auszug("src/client.cpp", "void client_impl::replace_session(const std::shared_ptr<client_impl> &self, any_stream stream,", markiert: ("self->stop_reconnecting();", "self->session_->close();", "std::make_shared<session>", "self->strand_, session::run(s),"))

+ *Wiederverbinden beenden.* Ein Versuch, neu zu verbinden, der vielleicht noch läuft, hat sich erledigt (@kap-client-wiederverbinden).
+ *Alte Sitzung schließen.* Ihre Leseschleife endet und lässt die Aufrufe scheitern, die noch auf ihr warten (@kap-sitzung-ende).
+ *Neue Sitzung anlegen.* Sie bekommt den Strand des Clients, den Bytestrom, die eingefrorene Handler-Tabelle und die Optionen. Jede Sitzung des Clients, auch jede nach einem Wiederverbinden, teilt sich dieselbe Tabelle.
+ *Leseschleife starten.* `session::run` läuft als Coroutine. Ihr Completion Handler räumt auf, wenn die Verbindung endet: Er setzt `session_` zurück, falls es noch diese Sitzung ist, und startet das Wiederverbinden, falls ein Ziel übergeben wurde und seitdem nichts dazwischenkam.

#auszug("src/client.cpp", "void client_impl::attach(any_stream stream) {")

`attach` nimmt einen Bytestrom, der schon verbunden ist: einen Unix-Domain-Socket, einen TLS-Strom nach dem Handshake oder ein Ende einer In-Memory-Pipe (@kap-verbindung-pipe). Es darf von jedem Thread kommen und gibt die Arbeit mit `dispatch` an den Strand. Ein Aufruf, den derselbe Thread danach startet, benutzt schon den neuen Strom: Beide gehen über denselben Strand, und ein Strand führt aus, was in ihn gestellt wird, in dieser Reihenfolge. Ein Ziel zum Wiederverbinden gibt `attach` nicht mit. Woher der Strom kam, weiß der Client nicht, und herstellen kann er ihn nicht.

== Ein Aufruf als zusammengesetzte Operation <kap-client-op>

#auszug("include/remote/client.h", "auto client::async_call(invocation<Result> call, Token &&token) {", davor: 1, markiert: ("std::string method{call.method()};", "std::move(call).params()"))

`client::async_call` läuft auf dem Thread des Aufrufers und tut wenig. Es packt in einen `call_request`, was der Aufruf braucht, und übergibt ihn `detail::async_call`:

#auszug("include/remote/detail/call.h", "struct call_request {", davor: 1)

- *`target`* ist eine `std::variant`: der Client selbst oder, für Aufrufe über einen Peer, ein `std::weak_ptr` auf dessen Sitzung (@kap-peer-lebensdauer). Ein Aufruf geht an genau eines von beiden. Beim Client nimmt jeder Versuch die Sitzung, die er gerade hat, so dass ein wiederholter Aufruf auch eine neue Verbindung erreicht.
- *`method`* ist eine Kopie. Die `invocation` zeigt mit einem `std::string_view` auf den Namen, und der Aufruf beginnt womöglich erst auf dem Strand, wenn die `invocation` und der String, auf den sie zeigt, schon weg sind.
- *`params`* wird verschoben, nicht kopiert: die Argumente, so wie `procedure::operator()` sie serialisiert hat. Deshalb nimmt `async_call` die `invocation` per Wert. Ein Temporärobjekt wie `add(1, 2)` gibt seine Bytes ohne Kopie weiter.
- *`timeout`* und *`idempotent`* stammen aus der `invocation`, also von `with_timeout` und von der Eigenschaft `remote::idempotent` der Prozedur.

#auszug("include/remote/detail/call.h", "auto async_call(call_request request,", davor: 1)

`async_compose` macht aus einem Objekt mit `operator()(Self &self)` eine Asio-Operation (@kap-grundlagen-compose). `Self` ist die laufende Operation: Sie trägt den Completion Handler, kennt dessen zugeordneten Executor, Allocator und Cancellation Slot und endet mit `self.complete(...)`. Der Strand im letzten Argument wird zum Executor für Handler, die keinen eigenen haben, und `async_compose` hält Arbeit auf ihm, solange die Operation läuft. Die Signatur, mit der die Operation endet, hängt vom Ergebnistyp ab: `void(std::exception_ptr, Result)`, bei `void` nur `void(std::exception_ptr)`. Die Ausnahme trägt Code und Meldung zusammen (@kap-fehler).

#auszug("include/remote/detail/call.h", "class call_op {", davor: 4, bis: "        start_on_strand(self, *state_);", markiert: ("enable_partial_cancellation", "make_state<call_state>"))

`call_op` läuft an zwei Stellen. Zuerst dort, wo das Token den Aufruf anstößt (@kap-grundlagen-compose): bei einem Callback oder `use_future` sofort, noch in `async_call`, bei `deferred` und `use_awaitable` erst beim `co_await`, in beiden Fällen auf dem Thread des Aufrufers. Das ist `start`. Wenn der Aufruf vorbei ist, läuft es wieder, diesmal auf dem Executor des Completion Handlers: Das ist `finish`. Bei `co_await` fallen beide Stellen zusammen, denn der Thread der Coroutine betreibt deren Executor, und das ist auch der Executor ihres Handlers. Bei einem Callback oder bei `use_future`, aufgerufen von einem beliebigen Thread, fallen sie nicht zusammen. Was zwischen Start und Abschluss geschieht, geschieht auf dem Strand (@kap-client-strandop). Beim Start

- legt `start` die Abbrucharten fest: `enable_partial_cancellation` lässt den terminalen und den partiellen Abbruch durch und filtert den totalen heraus. Ein totaler Abbruch verspricht, dass die Operation keine Wirkung hatte, und das kann ein Aufruf nicht versprechen, sobald seine Anfrage unterwegs ist (@kap-grundlagen-abbruch);
- legt es den Zustand an, einen `call_state`, mit dem zugeordneten Allocator des Handlers;
- und gibt ihn mit `start_on_strand` an den Strand.

#auszug("include/remote/detail/call.h", "    void finish(Self &self) {", markiert: ("return_after_cancellations", "state_.reset();", "result = {};"))

Zum Abschluss nimmt `finish` Fehler und Ergebnis aus dem Zustand, gibt den Zustand frei und ruft erst dann den Handler. Die Reihenfolge ist eine Regel von Asio: Speicher vom Allocator des Handlers muss zurückgegeben sein, bevor der Handler läuft, damit der Handler ihn gleich wieder benutzen kann, etwa für den nächsten Aufruf (@kap-lebensdauer-allocator). Auch das Handle der Antwort gibt `finish` vorher frei (`result = {}`): Der Wert ist umgewandelt, und die Bytes der Antwort braucht niemand mehr. Scheitert der Aufruf, übergibt `finish` ein standardkonstruiertes `Result{}`, weil die Signatur einen Wert verlangt.

Wer mit `use_awaitable` wartet, setzt auf dem Executor seiner Coroutine fort, denn das ist der Executor, der dem Handler von `use_awaitable` zugeordnet ist. Ein Callback ohne zugeordneten Executor läuft auf dem Strand des Clients, einer, den `bind_executor` an einen anderen Executor bindet, dort.

#entscheidung(
  [`async_compose` statt `co_spawn`],
  lage: [Bis Version 0.3.0 war ein Aufruf eine Coroutine, die `co_spawn` auf dem Strand startete. Asios eigene Operationen halten aber Regeln ein, die eine solche Coroutine nicht alle einhielt: Sie enden auf dem zugeordneten Executor ihres Handlers, holen ihren Speicher von seinem zugeordneten Allocator und geben ihn vor dem Aufruf des Handlers zurück, halten seinen Executor beschäftigt und unterstützen genau die Abbrucharten, die sie einhalten können.],
  optionen: [(a) Bei der Coroutine bleiben. Wenig Code, doch ihren Frame legt Asio mit eigenem Speicher an, und welche Abbrucharten gelten, bestimmt `co_spawn`. (b) Eine eigene Operation mit `async_compose`, deren Zustand selbst verwaltet wird.],
  wahl: [(b). Ein Aufruf verhält sich jetzt wie eine Operation von Asio. Der Preis ist der Code in `strand_op.h`: Die Operation muss selbst zwischen zwei Executoren wechseln und Abbrüche selbst weiterleiten. Seit der Umstellung baut auch `stream::async_next` auf denselben Schritten auf (@kap-streams-leser).],
  beleg: [#ort("include/remote/detail/call.h", "class call_op {"). Tests: „calls complete on the executor associated with their completion handler“, „calls allocate with the allocator associated with their completion handler“, „calls keep the executor of their completion handler busy“, „calls support partial cancellation“, „calls ignore total cancellation“.],
)

== Zwei Executoren: die Schritte von `strand_op.h` <kap-client-strandop>

Ein Aufruf berührt zwei Executoren. Der Executor des Completion Handlers gehört dem Aufrufer: ein Strand seiner Anwendung, ein anderer `io_context` oder, für einen Handler ohne eigenen, der Strand des Clients. Der Strand der Sitzung gehört der Verbindung, und nur auf ihm dürfen Sitzung und Verbindung berührt werden (@kap-nebenlaeufigkeit). Der Aufruf muss also vom Aufrufer auf den Strand hinüber, dort senden und warten, und zum Schluss auf den Executor des Handlers zurück.

Eine Regel bestimmt den ganzen Aufbau: *Die Operation `self` läuft nie auf dem Strand.* Sie läuft beim Start auf dem Thread des Aufrufers und danach nur noch auf dem Executor des Handlers. Jedes Mal, wenn eine mit `async_compose` gebaute Operation läuft, leert sie den Cancellation Slot, über den sie Abbrüche empfängt. Ein Abbruch kann aber jederzeit kommen, sobald der Aufruf begonnen hat, und zwar auf dem Executor des Handlers. Liefe die Operation auf dem Strand, also womöglich auf einem anderen Thread, griffen zwei Threads ungeschützt auf denselben Slot zu. Auf dem Strand wird `self` deshalb nur weitergetragen, nie aufgerufen:

#auszug("include/remote/detail/strand_op.h", "class strand_step {", davor: 1, markiert: ("get_executor() const noexcept { return state_->strand(); }", "get_allocator() const noexcept"))

`strand_step` ist der Completion Handler für die Arbeit auf dem Strand. Er hält `self` und einen Zeiger auf den Zustand. Sein zugeordneter Executor ist der Strand, also führt Asio ihn dort aus. Sein zugeordneter Allocator ist der des ursprünglichen Handlers, damit Asio auch die Operationen, auf die der Aufruf wartet, mit diesem Allocator anlegt. Einen Cancellation Slot hat er nicht: Abbrüche erreichen den Strand auf einem eigenen Weg. Was er tut, bestimmt der Parameter `Step`, einer von drei Schritten:

#auszug("include/remote/detail/strand_op.h", "struct begin_step {", davor: 2, zeilen: 41)

Was ein Schritt mit dem Zustand tut, steht im Zustand selbst. `strand_op_state` gibt die Schnittstelle vor, und `call_state` füllt sie aus: `begin()` beginnt und sagt, ob gewartet wird, `end_wait(ec)` wertet ein beendetes Warten aus und sagt, ob noch einmal gewartet wird, `signal()` ist der Timer, auf den gewartet wird, und `cancel()` nimmt einen weitergeleiteten Abbruch entgegen. So passen dieselben Schritte zu einem Aufruf und zum Warten auf das nächste Element eines Streams (@kap-streams-leser). @abb-strandop zeigt das Zusammenspiel.

#figure(
  diagram(
    spacing: (9mm, 12mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((-1.05, 0), text(weight: "bold", size: 8.5pt)[Aufrufer, \ Executor \ des Handlers], stroke: none),
    node((-1.05, 1.5), text(weight: "bold", size: 8.5pt)[Strand], stroke: none),
    node((0, 0), align(center)[`call_op::start` \ #klein[beim Anstoßen, \ auf dem Thread \ des Aufrufers]], name: <st>, fill: hell(farbe.nutzer), width: 31mm),
    node((1.6, 0), align(center)[Abbruch \ #klein[Weiterleiter: `post`, zählen]], name: <ab>, fill: hell(farbe.fehler), width: 30mm),
    node((3.2, 0), align(center)[`call_op::finish` \ #klein[Abbruch noch offen?]], name: <f>, fill: hell(farbe.nutzer), width: 30mm),
    node((4.85, 0), align(center)[Handler \ #klein[`complete`]], name: <h>, shape: fletcher.shapes.pill, fill: hell(farbe.nutzer)),
    node((0, 1.5), align(center)[`begin_step` \ #klein[`begin()`]], name: <b>, fill: hell(farbe.client), width: 26mm),
    node((1.6, 1.5), align(center)[`wait_step` \ #klein[`end_wait(ec)`; bei true \ wartet er noch einmal]], name: <w>, fill: hell(farbe.client), width: 30mm),
    node((3.2, 1.5), align(center)[`return_step` \ #klein[Arbeit halten, `dispatch`]], name: <r>, fill: hell(farbe.client), width: 30mm),
    node((1.6, 2.8), align(center)[`cancel()` \ #klein[`abort()`, `cancel_done()`]], name: <c>, fill: hell(farbe.fehler), width: 30mm),
    edge(<st>, <b>, "-|>", klein[`dispatch`], label-side: right),
    edge(<b>, <w>, "-|>", klein[true: \ `async_wait`]),
    edge(<w>, <r>, "-|>", klein[false]),
    edge(<b>, <r>, "-|>", bend: 28deg, klein[false: sofort fertig, `post`], label-side: left, label-pos: 0.6),
    edge(<ab>, <c>, "--|>", bend: -50deg),
    edge(<c>, <w>, "--|>", klein[weckt `signal`], label-side: right),
    edge(<r>, <f>, "-|>", shift: -5pt, klein[`dispatch(self)`], label-side: right),
    edge(<f>, <r>, "-|>", shift: -5pt, klein[ja: `post`], label-side: right),
    edge(<f>, <h>, "-|>", klein[nein], label-side: left),
  ),
  caption: [Die Schritte einer Operation aus `strand_op.h`. Oben läuft die Operation selbst: `start` beim Anstoßen auf dem Thread des Aufrufers, alles Weitere auf dem Executor des Handlers. Unten, auf dem Strand, wird sie nur getragen. Ein Abbruch kommt oben an und wirkt unten; `finish` geht noch einmal über den Strand, wenn ein weitergeleiteter Abbruch dort noch nicht gelaufen ist.],
) <abb-strandop>

=== Der Weg hin

#auszug("include/remote/detail/strand_op.h", "void start_on_strand(Self &self, State &state) {", davor: 1)

`start_on_strand` läuft in `start`, also beim Anstoßen auf dem Thread des Aufrufers. Es setzt einen Weiterleiter für Abbrüche in den Slot der Operation, falls der Aufrufer einen Slot verbunden hat, und gibt `begin_step` mit `dispatch` an den Strand. `dispatch` statt `post` hat einen Zweck: Betreibt der Thread des Aufrufers den Strand schon, beginnt der Aufruf sofort, noch während er angestoßen wird. Ein Handler, der auf dem Strand seiner Verbindung läuft und die Gegenseite aufruft (@kap-peer-rueckruf), schickt seine Anfrage damit vor allem hinaus, was er danach sendet („a call that a handler makes goes out before what the handler sends after it“). Scheitert das Starten, etwa weil kein Speicher mehr da ist, räumt `slot.clear()` den Weiterleiter wieder weg, denn er zeigt auf einen Zustand, den es dann nicht mehr gibt.

Endet der Aufruf schon in `begin()`, etwa weil es keine Verbindung gibt und kein weiterer Versuch erlaubt ist, stellt `begin_step` den `return_step` mit `post` in den Strand, statt ihn gleich auszuführen. `begin_step` läuft womöglich noch beim Anstoßen, und eine Asio-Operation ruft ihren Handler nie beim Anstoßen; bei einem Callback etwa liefe er sonst, bevor `async_call` zurückkehrt („calls that fail right away do not complete before async_call returns“). Warum in den Strand und nicht in den Executor des Handlers? Weil nicht jeder Executor `post` kann; ein Executor, der alles sofort an Ort und Stelle ausführt, kann es nicht.

=== Der Weg zurück

`return_step` gibt `self` mit `dispatch` an den Executor des Handlers zurück. Läuft dieser Thread den Executor nicht, stellt `dispatch` die Operation dort in die Warteschlange und weckt einen seiner Threads. Genau dazwischen lag ein Wettlauf, den ThreadSanitizer unter Linux fand (Fix 237cb58):

+ Der Thread des Strands stellt die Operation in die Warteschlange eines anderen `io_context`.
+ Dessen Thread nimmt sie sofort heraus. `finish` gibt den Zustand frei und mit ihm die Arbeit, die der Zustand auf dem Executor hielt, und ruft den Handler.
+ Der `io_context` hat keine Arbeit mehr. `run()` kehrt zurück, und der Nutzer zerstört ihn.
+ Der Thread des Strands steckt noch in `dispatch` und benachrichtigt die Bedingungsvariable des `io_context`, den es nicht mehr gibt.

Seit dem Fix hält `return_step` selbst Arbeit auf dem Executor des Handlers, bis `dispatch` zurückgekehrt ist, so wie Asio es für seine eigenen Operationen tut. Ein Test macht den Wettlauf sichtbar: Sein Executor hält an, nachdem er die Operation eingereiht hat. Ohne den Fix schlägt er fehl („calls keep the executor of their completion handler busy until they have left it“).

=== Abbrüche weiterleiten und zählen

Ein Abbruch kommt auf dem Executor des Handlers an, der Aufruf wartet aber auf dem Strand. Der Weiterleiter im Slot gibt ihn dorthin weiter:

#auszug("include/remote/detail/strand_op.h", "class cancellation_forwarder {", davor: 1)

Das Lambda in `post` hält einen rohen Zeiger auf den Zustand. Der Zustand darf also nicht freigegeben werden, bevor jeder weitergeleitete Abbruch auf dem Strand gelaufen ist. Dafür zählt er mit:

#auszug("include/remote/detail/strand_op.h", "    void cancel_posted() noexcept { ++cancels_posted_; }", davor: 1, zeilen: 7)

`cancel_posted()` zählt auf dem Executor des Handlers die Abbrüche, die zum Strand unterwegs sind (`cancels_posted_`), und `call_state::cancel()` meldet als Letztes mit `cancel_done()`, dass einer gelaufen ist (`cancels_done_`). Der erste Zähler wird nur auf dem Executor des Handlers berührt und ist eine gewöhnliche Zahl. Der zweite wird auf dem Strand geschrieben und auf dem Executor des Handlers gelesen; er ist ein `std::atomic`, mit `release` beim Schreiben und `acquire` beim Lesen. Was `cancel()` vorher tat, ist damit sichtbar, wenn `finish` den Stand liest.

#auszug("include/remote/detail/strand_op.h", "bool return_after_cancellations(Self &self, State &state) {", davor: 5)

Ist ein Abbruch noch unterwegs, geht die Operation noch einmal über den Strand (@abb-client-abbruch-kreuzt). Ein Strand führt aus, was in ihn gestellt wird, in dieser Reihenfolge: Wenn `return_step` dort läuft, sind alle Abbrüche gelaufen, die vorher kamen. Neue kommen nicht hinzu, denn beim ersten Lauf von `finish` hat die Operation ihren Slot schon geleert und damit den Weiterleiter zerstört.

#figure(
  sequenz(
    (([Executor des Handlers], farbe.nutzer), ([Strand], farbe.client)),
    (
      (1, 1, [Antwort: `complete()` stellt `wait_step` in die Warteschlange], farbe.client),
      (0, 0, [Abbruch: der Weiterleiter zählt, `cancels_posted_` = 1], farbe.nutzer),
      (0, 1, [`post(cancel)`, hinter `wait_step`]),
      (1, 1, [`wait_step`: `done`, also fertig; `return_step`], farbe.client),
      (1, 0, [`dispatch(self)`]),
      (0, 0, [`finish`: 1 weitergeleitet, 0 gelaufen], farbe.nutzer),
      (0, 1, [`post(return_step)`]),
      (1, 1, [`cancel()`: schon fertig, nichts zu tun; `cancel_done()`], farbe.client),
      (1, 1, [`return_step`], farbe.client),
      (1, 0, [`dispatch(self)`]),
      (0, 0, [`finish`: 1 = 1; Zustand freigeben, Handler rufen], farbe.nutzer),
    ),
    breite: 7.4,
  ),
  caption: [Ein Abbruch kreuzt die Antwort. Ohne den zweiten Weg über den Strand liefe `cancel()` auf einem freigegebenen Zustand.],
) <abb-client-abbruch-kreuzt>

Kann ein Abbruch auch den Start überholen? Nein. Der Weiterleiter kommt in den Slot, bevor `begin_step` in den Strand geht, und ein Abbruch, den der Aufrufer danach auslöst, stellt `cancel()` erst hinter `begin_step` in denselben Strand. Die Tests „cancellations that race with responses are safe“ und „a cancellation that crosses the response runs before the call's state is freed“ prüfen die Reihenfolgen.

=== Speicher und Arbeit

#auszug("include/remote/detail/strand_op.h", "state_ptr<State> make_state(const Allocator &allocator, const Executor &executor, Args &&...args) {", davor: 4)

Den Zustand legt `allocated_state` an, abgeleitet vom eigentlichen Zustand. Es holt den Speicher vom zugeordneten Allocator des Handlers, umgebunden auf den eigenen Typ, und merkt sich eine Kopie, damit `destroy()` den Speicher mit demselben Allocator zurückgeben kann. Hat der Handler keinen eigenen Allocator, also `std::allocator<void>`, nimmt es Asios `recycling_allocator`, der freigegebene Blöcke je Thread zur Wiederverwendung aufhebt, wie Asio es für die eigenen Operationen tut. Der konkrete Typ hängt vom Allocator und vom Executor des Handlers ab; `call_op` kennt nur `call_state`. Deshalb gibt die virtuelle Funktion `destroy()` den Speicher frei, und `state_ptr`, ein `std::unique_ptr` mit eigenem Deleter, ruft sie statt `delete`.

Außerdem hält `allocated_state` einen `executor_work_guard` auf dem Executor des Handlers. Ein `io_context`, auf dem nur der Aufrufer wartet, hätte sonst nichts zu tun, während der Aufruf auf dem Strand eines anderen Kontexts wartet, und `run()` kehrte zu früh zurück („calls keep the executor of their completion handler busy“).

#merke[Auf dem Thread des Aufrufers, beim Anstoßen: starten, also den Zustand anlegen, den Weiterleiter einsetzen und `begin_step` an den Strand geben. Auf dem Strand: senden, warten, aufgeben, erneut senden. Auf dem Executor des Handlers: Abbrüche annehmen, das Ergebnis umwandeln, den Zustand freigeben, den Handler rufen. Auf dem Strand läuft die Operation selbst nie; dort wird sie nur weitergetragen.]

#erklaeren[`async_call` startet auf dem Thread des Aufrufers, wechselt für Senden und Warten auf den Strand der Verbindung und endet auf dem Executor des Completion Handlers. Auf dem Strand wird die Operation nur weitergetragen, nie ausgeführt, weil jede Ausführung ihren Cancellation Slot leert, über den gleichzeitig ein Abbruch kommen kann. Abbrüche gehen per `post` auf den Strand und werden gezählt, damit der Zustand erst freigegeben wird, wenn alle gelaufen sind.]

== `call_state`: Versuche auf dem Strand

#auszug("include/remote/detail/call.h", "    call_request request_;", bis: "bool finished_ = false;")

Ein `call_state` bewegt sich nie: Solange ein Versuch wartet, kennt die Sitzung seinen `pending_call` per Adresse. Darum sind Kopieren und Verschieben gelöscht, und der Zustand liegt auf dem Heap, nicht in der Operation. Alle Mitglieder, die mit „strand“ markiert sind, berührt nur der Strand. Die Flags beschreiben, wo der Aufruf gerade steht: `waiting_` heißt, ein Versuch wartet auf seine Antwort, `retrying_`, der Aufruf wartet vor dem nächsten Versuch, `cancelled_`, er wurde abgebrochen, und `finished_`, er ist fertig.

#auszug("src/call.cpp", "bool call_state::begin() noexcept {", zeilen: 26, markiert: ("closes_ = c->closes();", "session_ = session_of(request_.target);", "session_->start_call("))

`begin()` merkt sich, wie oft der Client schon geschlossen wurde (@kap-client-wiederholen), und macht den ersten Versuch. `send()` holt die Sitzung des Ziels, beim Client die aktuelle, beim Peer die hinter dem `std::weak_ptr`. Fehlt sie, scheitert der Versuch mit `not_connected`. Sonst setzt `start_call` die Frist, vergibt die Nachrichten-ID, trägt den Aufruf ein und stellt die Anfrage in die Schreib-Queue (@kap-sitzung-ausgehend). Scheitert ein Versuch sofort, entscheidet `retry()`, ob es einen weiteren gibt.

#auszug("src/call.cpp", "bool call_state::end_wait(const boost::system::error_code &ec) noexcept {", markiert: ("session_->abandon_call(call_);", "return retry();"))

`end_wait` läuft, wenn das Warten auf `signal()` endet, und unterscheidet zwei Arten des Wartens. War es die Wartezeit vor einem erneuten Senden (`retrying_`), wird jetzt gesendet, außer der Aufruf wurde inzwischen abgebrochen. War es das Warten auf die Antwort, zeigt `call_.done`, ob die Antwort da ist. Ist sie es nicht, lief die Frist ab oder der Aufruf wurde abgebrochen: `abandon_call` trägt ihn aus und schickt `remote.cancel`, damit die Gegenseite den Handler abbricht (@kap-sitzung-abbruch). Die Sitzung gibt der Aufruf auf dem Strand frei, wo sie hingehört. Hat der Versuch einen Fehler, entscheidet wieder `retry()`. @abb-versuch zeigt den ganzen Ablauf.

#figure(
  diagram(
    spacing: (7mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), [`begin()`], name: <a>, shape: fletcher.shapes.pill, fill: hell(farbe.client)),
    node((0, 1), align(center)[`send()` \ #klein[Sitzung holen, `start_call`]], name: <s>, fill: hell(farbe.client), width: 34mm),
    node((0, 2), align(center)[warten auf `signal()`], name: <w>, fill: hell(farbe.client), width: 34mm),
    node((0, 3), align(center)[`done`?], name: <d>, shape: fletcher.shapes.diamond, fill: hell(farbe.sitzung)),
    node((1, 3), align(center)[`abandon_call` \ #klein[`remote.cancel` senden; \ `timed_out` oder `operation_aborted`]], name: <ab>, fill: hell(farbe.fehler), width: 38mm),
    node((0, 4), align(center)[Fehler?], name: <e>, shape: fletcher.shapes.diamond, fill: hell(farbe.sitzung)),
    node((0, 5), align(center)[Ergebnis], name: <ok>, shape: fletcher.shapes.pill, fill: hell(farbe.server)),
    node((2, 4), align(center)[erneut \ senden?], name: <r>, shape: fletcher.shapes.diamond, fill: hell(farbe.client)),
    node((3, 4), align(center)[Fehler an \ den Handler], name: <ko>, shape: fletcher.shapes.pill, fill: hell(farbe.fehler)),
    node((2, 5), align(center)[warten: \ `wait_after(n)`], name: <wa>, fill: hell(farbe.client), width: 28mm),
    edge(<a>, <s>, "-|>"),
    edge(<s>, <w>, "-|>", klein[gesendet], label-side: left),
    edge(<s>, (2, 1), <r>, "-|>", klein[gescheitert: keine Sitzung, \ Senden unmöglich], label-side: left, label-pos: 0.25),
    edge(<w>, <d>, "-|>"),
    edge(<d>, <ab>, "-|>", klein[nein], label-side: left),
    edge(<d>, <e>, "-|>", klein[ja], label-side: left),
    edge(<ab>, <r>, "-|>"),
    edge(<e>, <r>, "-|>", klein[ja], label-side: left),
    edge(<e>, <ok>, "-|>", klein[nein], label-side: left),
    edge(<r>, <ko>, "-|>", klein[nein], label-side: left),
    edge(<r>, <wa>, "-|>", klein[ja], label-side: left),
    edge(<wa>, (3, 5), <ko>, "-|>", klein[abgebrochen], label-side: right, label-pos: 0.3),
    edge(<wa>, (2, 6), (-1, 6), (-1, 1), <s>, "-|>", klein[abgelaufen: nächster Versuch], label-side: left, label-pos: 0.3),
  ),
  caption: [Ein Aufruf als Folge von Versuchen. Alles läuft auf dem Strand; nur „Ergebnis“ und „Fehler an den Handler“ führen zurück zum Executor des Handlers. Wann „erneut senden?“ mit Ja antwortet, zeigt @tab-wiederholen.],
) <abb-versuch>

#auszug("src/call.cpp", "void call_state::cancel() noexcept {", zeilen: 18)

Ein Abbruch des Aufrufers und `close()` des Clients wirken gleich: `abort()` setzt `cancelled_` und bricht das Warten ab, falls der Aufruf noch nicht fertig ist. Den Rest erledigt `end_wait`, wenn der Timer aufwacht. `cancel()` tut dasselbe und meldet danach, dass der weitergeleitete Abbruch gelaufen ist.

Und wenn die Operation nie zu Ende kommt? Wird der `io_context` zerstört, während ein Aufruf wartet, zerstört er die wartende Operation und mit ihr den Zustand:

#auszug("src/call.cpp", "call_state::~call_state() {")

Der Destruktor trägt den Aufruf dann aus der Sitzung und aus `retrying_` aus. Er darf das, obwohl er nicht auf dem Strand läuft: Den Strand führt dann niemand mehr aus, und dieser Thread ist der einzige, der noch etwas berührt (@kap-lebensdauer).

== Der Timer als Signal <kap-client-timer>

Ein wartender Aufruf muss auf drei Ereignisse reagieren: Die Antwort kommt, die Frist läuft ab, oder der Aufrufer bricht ab. Asio bietet kein fertiges „Ereignis“, auf das eine Operation warten könnte. `remote` nimmt einen `steady_timer`, der zur Frist abläuft, und unterscheidet die Fälle über das Ergebnis des Wartens und das Feld `done`:

#auszug("include/remote/detail/call.h", "struct pending_call {", davor: 2)

#auszug("src/call.cpp", "void pending_call::complete() {")

Die Sitzung trägt den `pending_call` unter seiner Nachrichten-ID ein und setzt die Frist. Kommt die Antwort, legt sie Ergebnis oder Fehler hinein und ruft `complete()`; endet die Verbindung, legt sie den Grund hinein und ruft ebenfalls `complete()` (@kap-sitzung-ende). Seit 0.4.0 hat der Timer eine zweite Aufgabe: Er misst auch die Wartezeit vor dem erneuten Senden. Dafür stellt `retry()` ihn auf die Wartezeit um, und `end_wait` erkennt an `retrying_`, worauf gewartet wurde. @tab-timer stellt alle Fälle zusammen.

#figure(
  table(
    columns: (1.5fr, auto, auto, 1.5fr),
    table.header[Der Timer wacht auf, weil …][`ec`][`done`][`end_wait` …],
    table.cell(colspan: 4, text(weight: "bold")[Warten auf die Antwort]),
    [die Antwort kam und `complete()` ihn abbrach], [`operation_aborted`], [true], [liefert das Ergebnis; bei einer Fehlerantwort entscheidet `retry()`],
    [die Verbindung endete und `fail_pending_calls` `complete()` rief], [`operation_aborted`], [true], [scheitert mit dem Grund, etwa `eof`; `retry()` entscheidet],
    [die Frist ablief], [Erfolg], [false], [schickt `remote.cancel` und scheitert mit `timed_out`; `retry()` entscheidet],
    [der Aufrufer abbrach und `cancel()` `abort()` rief], [`operation_aborted`], [false], [schickt `remote.cancel` und scheitert mit `operation_aborted`, ohne Wiederholung],
    table.cell(colspan: 4, text(weight: "bold")[Warten vor dem erneuten Senden]),
    [die Wartezeit ablief], [Erfolg], [–], [sendet den nächsten Versuch],
    [`close()` oder ein Abbruch `abort()` rief], [`operation_aborted`], [–], [scheitert mit `operation_aborted`],
  ),
  caption: [Wie `end_wait` die Fälle unterscheidet. Beim Warten auf die Antwort entscheidet `done`, nicht das Ergebnis des Wartens.],
) <tab-timer>

Ohne Frist läuft der Timer bis `time_point::max()`, also nie ab. Dann bleiben die Fälle Antwort, Abbruch und Ende der Verbindung.

#vorsicht[Ein Wettlauf ist eingebaut und wird richtig entschieden: Läuft die Frist ab und kommt im selben Moment die Antwort, steht `wait_step` womöglich schon mit „Erfolg“ in der Warteschlange des Strands, wenn `complete()` den Timer abbrechen will. `cancel()` wirkt dann nicht mehr. Weil `end_wait` zuerst `done` prüft, gewinnt trotzdem die Antwort, sobald sie vor `wait_step` eingetragen wurde. Umgekehrt findet eine Antwort, die nach dem Aufgeben kommt, keinen wartenden Aufruf mehr; die Sitzung verwirft sie und gibt nur die Nachrichten-ID frei (@kap-sitzung-ausgehend).]

#entscheidung(
  [Ein Timer als Signal],
  lage: [Ein wartender Aufruf braucht etwas, auf das er warten kann und das andere aufwecken können, mit Frist und mit Abbruch.],
  optionen: [(a) `experimental::channel` oder eine Promise. Experimentell bzw. ohne Frist. (b) Ein eigener Completion Handler je Aufruf, in der Tabelle der Sitzung gespeichert. Viel Code für Abbruch und Lebensdauer. (c) Ein `steady_timer`, dessen Ablauf die Frist ist und dessen `cancel()` das Aufwecken.],
  wahl: [(c). Frist, Aufwecken und Abbruch fallen in einen einzigen Wartepunkt, der Unterschied zwischen den Fällen steckt in `done`. Derselbe Timer misst auch die Wartezeit vor dem erneuten Senden, und ein Stream wartet auf dieselbe Weise auf sein nächstes Element.],
  beleg: [`pending_call` in #ort("include/remote/detail/call.h", "struct pending_call {"). Tests: „late responses to cancelled calls are discarded“, „calls cancelled by the caller report operation_aborted rather than timed_out“, die Tests mit dem Tag `[timeout]`.],
)

@abb-client-sequenz zeigt den Fall einer abgelaufenen Frist von Anfang bis Ende.

#figure(
  sequenz(
    (([Aufrufer], farbe.nutzer), ([`call_state`], farbe.client), ([Sitzung], farbe.sitzung), ([Server], farbe.server)),
    (
      (0, 1, [`async_call(add(1, 2))`]),
      (1, 2, [`start_call`: msgid 7, Frist]),
      (2, 3, [`[0, 7, "add", [1, 2]]`], farbe.transport),
      (1, 1, [wartet auf `signal`], farbe.client),
      (none, none, [die Frist läuft ab, bevor der Server antwortet]),
      (1, 1, [`end_wait`: nicht `done`], farbe.client),
      (1, 2, [`abandon_call`]),
      (2, 3, [`remote.cancel [7]`], farbe.transport),
      (1, 0, [`timed_out`]),
      (3, 2, [späte Antwort `[1, 7, nil, 3]`], farbe.transport),
      (2, 2, [verworfen, msgid 7 frei], farbe.sitzung),
    ),
    breite: 3.7,
  ),
  caption: [Ein Aufruf einer Prozedur, die nicht idempotent ist, und dessen Frist abläuft. Die Gegenseite bricht ihren Handler ab; ihre Antwort, die trotzdem kommt, gibt nur die Nachrichten-ID frei.],
) <abb-client-sequenz>

== Fristen <kap-client-fristen>

#auszug("src/call.cpp", "std::chrono::steady_clock::time_point deadline_after(std::chrono::milliseconds timeout) noexcept {")

Null oder negativ heißt: keine Frist. Bemerkenswert ist der Schutz vor Überlauf. `steady_clock` zählt in Nanosekunden. `std::chrono::milliseconds::max()` in Nanosekunden umgerechnet und auf `now()` addiert, läuft über und ergäbe einen Zeitpunkt in der Vergangenheit, also eine sofort abgelaufene Frist. `deadline_after` vergleicht deshalb in Millisekunden mit dem, was bis `time_point::max()` noch Platz hat, und behandelt zu große Werte wie „keine Frist“ („non-positive and huge call timeouts disable the timeout“). Die Funktion steht in `call.cpp`, weil auch Streams sie brauchen (@kap-streams-leser).

Die Frist setzt die Sitzung, wenn sie einen Versuch einträgt: `call.signal.expires_at(deadline_after(timeout.value_or(call_timeout_)))`. Es gibt also zwei Quellen:

- `options::call_timeout` gilt für jeden Aufruf, den diese Seite macht.
- `invocation::with_timeout(t)` gilt für einen Aufruf und ersetzt `call_timeout`, auch nach oben. `with_timeout(0ms)` schaltet die Frist für diesen Aufruf ab.

Weil `start_call` bei jedem Versuch läuft, gilt die Zeitgrenze für jeden Versuch neu, nicht für den Aufruf als Ganzes. `with_timeout` ist ein Member mit `&&`-Qualifizierer. Es lässt sich nur auf einem temporären oder verschobenen Objekt aufrufen, etwa `add(1, 2).with_timeout(1s)`, und gibt die `invocation` verschoben zurück.

#vorsicht[Eine Frist ist lokal. `timed_out` heißt nur, dass keine Antwort rechtzeitig kam, nicht, dass die Gegenseite den Aufruf nicht ausgeführt hat. Auch `remote.cancel` erreicht einen Handler womöglich erst, wenn er fertig ist. Deshalb sendet der Client nach einer Zeitüberschreitung nur Aufrufe idempotenter Prozeduren erneut (@kap-client-wiederholen).]

== Das Ergebnis umwandeln <kap-client-ergebnis>

Die Antwort ordnet die Sitzung zu (@kap-sitzung-ausgehend). Bei Erfolg legt sie das Ergebnisobjekt und das Handle der ganzen Nachricht in den `pending_call`, bei einer Fehlerantwort eine Ausnahme aus `make_exception`, die Code und Meldung der Gegenseite trägt (@kap-protokoll-fehler). Den Rest erledigt `finish` auf dem Executor des Handlers. Zuerst holt es das Ergebnis aus dem Zustand:

#auszug("src/call.cpp", "msgpack::object_handle call_state::take_result() noexcept {")

Das Handle der Antwort besitzt die Zone der ganzen Nachricht, das Ergebnis ist nur ein Teil davon. `take_result` baut deshalb ein neues Handle aus dem Ergebnisobjekt und der Zone der Antwort. So wandert die Zone mit dem Ergebnis zum Executor des Handlers, und die Bytes bleiben gültig, solange das Ergebnis auf sie zeigt (@kap-lebensdauer-msgpack). Dann wandelt `convert_result` es um:

#auszug("include/remote/detail/result.h", "T convert_value(const msgpack::object &value) {", davor: 3, zeilen: 15)

`convert_result<Result>` ruft `convert_value` auf, außer bei `void`: Da zeigt die Antwort nur, dass der Aufruf fertig ist. Passt das Ergebnis nicht zum Typ, wirft msgpack `type_error`, und daraus wird `invalid_result` („results that do not match the declared type are reported“). Dieselbe Funktion wandelt die Elemente von Streams um. Dass dies erst auf dem Executor des Handlers geschieht, ist Absicht: Nur hier ist der Typ bekannt, auf dem Strand ist ein Aufruf typfrei. Das hält den Code auf dem Strand klein und in `call.cpp`, statt ihn für jeden Ergebnistyp neu zu übersetzen.

== Wiederholen <kap-client-wiederholen>

Ein Aufruf, der scheitert, darf erneut gesendet werden, insgesamt bis zu `options::max_attempts` Mal. Voreingestellt ist 1, also keine Wiederholung. Ob es einen weiteren Versuch gibt, entscheidet `retry()`:

#auszug("src/call.cpp", "bool call_state::retry() noexcept {", markiert: ("if (code != condition::retryable", "c->add_retrying(*this, closes_)", "policy.wait_after(attempts_)"))

Der Reihe nach:

+ *Ausgeschlossen* sind abgebrochene Aufrufe, Aufrufe über einen Peer (`client()` ist dann `nullptr`; die Verbindung eines Peers kommt nicht wieder) und Aufrufe, deren Versuche aufgebraucht sind. Streams und Benachrichtigungen kommen gar nicht hierher; sie werden einmal gesendet.
+ *Der Fehler muss vorübergehend sein*, also zur Bedingung `retryable` gehören (@kap-fehler-bedingungen).
+ *Und erneut senden muss sicher sein.* Entweder hat die Gegenseite den Aufruf nicht ausgeführt (`not_executed`), oder die Prozedur ist als `remote::idempotent` deklariert, so dass zweimal ausführen dasselbe bewirkt wie einmal.
+ *Nicht nach `close()`.* `add_retrying` trägt den Aufruf in `retrying_` ein, außer `close()` lief, seit er begann.
+ *Warten.* Der Timer `signal` läuft jetzt bis zum Ende der Wartezeit, und `end_wait` sendet danach den nächsten Versuch.

#figure(
  table(
    columns: (1.7fr, auto, auto, auto, auto),
    table.header[Fehler des Versuchs][`retryable`][`not_executed`][nicht idempotent][idempotent],
    [`not_connected`: keine Verbindung], [ja], [ja], [erneut], [erneut],
    [`overloaded`, `shutting_down`: von der Gegenseite abgelehnt], [ja], [ja], [erneut], [erneut],
    [`timed_out`], [ja], [nein], [–], [erneut],
    [`eof`, `connection_reset` u. a.: Verbindung endete, während der Aufruf wartete], [ja], [nein], [–], [erneut],
    [`unknown_procedure`, `invalid_arguments`], [nein], [ja], [–], [–],
    [`procedure_failed`, `invalid_result`, `protocol_error`, `message_too_large`], [nein], [nein], [–], [–],
    [`operation_aborted`: abgebrochen oder geschlossen], [nein], [nein], [–], [–],
  ),
  caption: [Welche Fehler zu einem weiteren Versuch führen, sofern `max_attempts` noch einen erlaubt.],
) <tab-wiederholen>

Abgelehnte Aufrufe (`overloaded`, `shutting_down`) sendet der Client also auch dann erneut, wenn die Prozedur nicht idempotent ist: Die Gegenseite lehnt sie ab, bevor ein Handler läuft (@kap-sitzung-gegendruck, @kap-sitzung-auslaufen). Fehlt die Verbindung, warten Aufrufe mit genug Versuchen das Wiederverbinden ab (@kap-client-wiederverbinden).

#entscheidung(
  [Erneut senden nur, wenn es sicher ist],
  lage: [Ein Aufruf scheitert an einer abgebrochenen Verbindung, an einer Zeitüberschreitung oder weil die Gegenseite ihn ablehnt. Erneut senden kann helfen, aber nicht jede Prozedur verträgt es, zweimal ausgeführt zu werden.],
  optionen: [(a) Nie wiederholen; der Nutzer wiederholt selbst. Jeder schreibt dieselbe Schleife, und viele wiederholen auch nach `timed_out`. (b) Wiederholen bei jedem vorübergehenden Fehler. Eine Überweisung, deren Antwort zu spät kam, liefe zweimal. (c) Wiederholen bei einem vorübergehenden Fehler, wenn die Gegenseite den Aufruf sicher nicht ausgeführt hat oder die Prozedur idempotent ist.],
  wahl: [(c). Die Unterscheidung steckt in den Fehlerbedingungen `retryable` und `not_executed`. Ob eine Prozedur idempotent ist, sagt ihre Deklaration im gemeinsamen Header, nicht jeder einzelne Aufruf. Im Beispiel sind `put`, `get` und `keys` markiert; `erase` nicht, denn ein zweiter Lauf meldet, es habe nichts zu löschen gegeben.],
  beleg: [#ort("src/call.cpp", "if (code != condition::retryable"). Tests: „idempotent calls that time out are sent again“, „calls that are not idempotent are not sent again after a timeout“, „calls that the other side did not run are sent again, even if not idempotent“, „calls that are not idempotent fail with their connection“, „calls are sent max_attempts times at most“.],
)

=== Wartezeiten

#auszug("src/retry.cpp", "std::chrono::milliseconds retry_policy::wait_after(std::size_t failures) const noexcept {")

Nach dem ersten Fehlversuch wartet der Client `retry_delay` (voreingestellt 100 ms), nach jedem weiteren doppelt so lange, höchstens `max_retry_delay` (10 s). Die Verdopplung vergleicht vorher mit der Hälfte der Obergrenze und kann deshalb nicht überlaufen. Zum Schluss wird die Wartezeit um einen zufälligen Teil von bis zu der Hälfte verkürzt (@abb-wartezeiten). Weil verkürzt und nicht verlängert wird, überschreitet keine Wartezeit `max_retry_delay`. Dieselbe Rechnung gilt für das Wiederverbinden.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let werte = ((1, 100), (2, 200), (3, 400), (4, 800), (5, 1000), (6, 1000))
    let sy = 0.0042
    line((0, 0), (9.2, 0), mark: (end: ">", fill: black), stroke: 0.5pt)
    line((0, 0), (0, 4.8), mark: (end: ">", fill: black), stroke: 0.5pt)
    for ms in (250, 500, 750, 1000) {
      line((-0.08, ms * sy), (0.08, ms * sy), stroke: 0.5pt)
      content((-0.15, ms * sy), anchor: "east", text(size: 7.5pt)[#ms ms])
      line((0.1, ms * sy), (8.8, ms * sy), stroke: (paint: luma(205), dash: "dotted", thickness: 0.4pt))
    }
    for (n, w) in werte {
      let x = n * 1.35
      rect((x - 0.28, w / 2 * sy), (x + 0.28, w * sy), fill: hell(farbe.client), stroke: 0.6pt + farbe.client)
      content((x, -0.3), text(size: 7.5pt)[#n])
    }
    content((9.2, -0.7), anchor: "east", text(size: 7.5pt)[Zahl der Fehlversuche])
    content((0.2, 4.8), anchor: "west", text(size: 7.5pt)[Wartezeit vor dem nächsten Versuch])
  }),
  caption: [Mögliche Wartezeiten mit `retry_delay = 100ms` und `max_retry_delay = 1s`. Jede Wartezeit fällt zufällig in ihren Balken.],
) <abb-wartezeiten>

#auszug("src/retry.cpp", "std::minstd_rand &generator() noexcept {", davor: 3)

#entscheidung(
  [Wartezeiten, die wachsen und zufällig kürzer werden],
  lage: [Fällt ein Server aus, scheitern die Aufrufe vieler Clients im selben Moment. Versuchen alle nach derselben Zeit erneut, trifft den Server beim Wiederanlauf eine Welle.],
  optionen: [(a) Feste Wartezeit. Die Welle kommt wieder, Takt für Takt. (b) Exponentiell wachsende Wartezeit. Sie entlastet über die Zeit, aber Clients, die gleichzeitig scheiterten, bleiben im Gleichschritt. (c) Wachsend und um einen Zufallsanteil verkürzt.],
  wahl: [(c). Der Zufall muss nur dafür sorgen, dass sich die Wartezeiten verschiedener Clients unterscheiden. Er kommt aus einem `std::minstd_rand` je Thread, gesät aus Uhr und Thread-ID. Das kann, anders als `std::random_device`, nicht scheitern, und weil jeder Thread seinen eigenen Generator hat, braucht es keinen Lock.],
  beleg: [#ort("src/retry.cpp", "std::chrono::milliseconds retry_policy::wait_after(std::size_t failures) const noexcept {"). Tests: „the waits between attempts double up to the limit, shortened by up to half“, „the waits between attempts do not overflow“, „options without retries mean one attempt, without waiting“.],
)

=== Geteilte Argumente

#auszug("src/call.cpp", "outgoing_message call_state::next_request() {")

Jeder Versuch braucht dieselben Argumente. Darf ein Aufruf nur einmal gesendet werden, wandern die Bytes direkt in die Anfrage, ohne Kopie und ohne Zähler. Darf er öfter gesendet werden, kommen sie beim ersten Versuch in einen `std::shared_ptr<const msgpack::sbuffer>`, und jeder Versuch verweist darauf (`shared_payload`). Die Verbindung schreibt den Kopf, den die Sitzung für die Nachrichten-ID des Versuchs packt, und dahinter die geteilten Bytes, im selben Gather-Write (@kap-verbindung-senden). Kopiert wird nichts, auch nicht für den zehnten Versuch.

=== Schließen beendet das Warten

#auszug("src/client.cpp", "bool client_impl::add_retrying(call_state &call, std::uint64_t closes_seen) {")

`retrying_` enthält die Aufrufe, die vor dem nächsten Versuch warten, damit `close()` ihr Warten beenden kann. Der Zähler `closes_` schließt eine Lücke: Ein Aufruf, der begann, bevor `close()` lief, und dessen Versuch erst danach scheitert, darf sich nicht mehr eintragen. Ohne den Zähler käme er nach dem Schließen in die Menge, die `close()` schon abgearbeitet hat, und würde später erneut gesendet, über einen Client, den der Nutzer geschlossen hat. Darum merkt sich `begin()` den Stand von `closes_`, und `add_retrying` vergleicht ihn („closing the client ends the calls that wait to be sent again“, „cancelled calls are not sent again“).

== Wiederverbinden <kap-client-wiederverbinden>

Mit `options::reconnect` verbindet sich ein Client neu, wenn seine Verbindung abbricht. Der Completion Handler von `session::run` startet dafür die Coroutine `reconnect`, wenn `replace_session` ein Ziel bekam und `generation_` noch den Stand hat, den er beim Anlegen der Sitzung kannte:

#auszug("src/client.cpp", "boost::asio::awaitable<void> client_impl::reconnect(std::shared_ptr<client_impl> self, connect_target target,", markiert: ("self->retries_.wait_after(failures)", "co_await open(self->strand_, target);", "replace_session(self, std::move(stream), std::move(target));"))

Die Schleife wartet zuerst, wie vor einem erneuten Senden, und verbindet dann. Gelingt es, wird die neue Verbindung mit `replace_session` zur Verbindung des Clients, und deren Leseschleife bekommt wieder das Ziel mit, für den nächsten Abbruch. Scheitert es, wartet die Schleife länger. Einen Hostnamen löst `open` bei jedem Versuch neu auf; ein Server, der umgezogen ist, wird so gefunden. Solange der Client keine Verbindung hat, scheitern Aufrufe mit `not_connected`. Das gehört zu `not_executed`, und mit `max_attempts` warten die Aufrufe die neue Verbindung ab („idempotent calls are sent again over the new connection“).

#auszug("src/client.cpp", "void client_impl::stop_reconnecting() {")

Das Wiederverbinden beenden `close()`, `attach()` und jede Verbindung, die `async_connect()` herstellt, denn alle laufen durch `stop_reconnecting`. Gar nicht erst neu verbunden wird eine Verbindung aus `attach()`, und ebenso wenig eine, die `async_connect()` nicht herstellen konnte: Dann meldet `async_connect` den Fehler, und der Nutzer entscheidet. @abb-wiederverbinden fasst die Schleife zusammen.

#figure(
  diagram(
    spacing: (12mm, 10mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[verbunden \ #klein[`session::run` läuft]], name: <v>, fill: hell(farbe.sitzung), width: 34mm),
    node((0, 1), align(center)[Ziel da und \ Generation gleich?], name: <q>, shape: fletcher.shapes.diamond, fill: hell(farbe.client)),
    node((0, 2), align(center)[warten \ #klein[`wait_after(n)`]], name: <w>, fill: hell(farbe.client), width: 34mm),
    node((0, 3), align(center)[verbinden \ #klein[`open(target)`: auflösen, verbinden]], name: <o>, fill: hell(farbe.client), width: 40mm),
    node((1.3, 2.5), align(center)[Ende], name: <e>, shape: fletcher.shapes.pill, fill: hell(farbe.nutzer)),
    edge(<v>, <q>, "-|>", klein[Verbindung endet], label-side: left),
    edge(<q>, <w>, "-|>", klein[ja: `reconnect` starten], label-side: left),
    edge(<q>, (1.3, 1), <e>, "-|>", klein[nein], label-side: left),
    edge(<w>, <o>, "-|>"),
    edge(<o>, <w>, "-|>", bend: 75deg, klein[Fehler: $n + 1$], label-side: left),
    edge(<o>, (-1.3, 3), (-1.3, 0), <v>, "-|>", klein[Erfolg: \ `replace_session`], label-side: left, label-pos: 0.5),
    edge(<w>, <e>, "-|>", klein[Abbruch oder \ neue Generation], label-side: left, label-pos: 0.5, label-sep: 0.8em),
    edge(<o>, <e>, "-|>"),
  ),
  caption: [Die Schleife des Wiederverbindens. `stop_reconnecting` beendet sie aus jedem Zustand: das Abbruchsignal im Warten und im Verbinden, der Generationszähler an jeder Entscheidung.],
) <abb-wiederverbinden>

#entscheidung(
  [Generationszähler und Abbruchsignal],
  lage: [Das Wiederverbinden muss enden, sobald der Client geschlossen wird, eine andere Verbindung bekommt oder selbst neu verbindet, egal, ob es gerade wartet, verbindet, schon fertig ist oder noch gar nicht begonnen hat.],
  optionen: [(a) Nur ein Abbruchsignal. Es erreicht die Coroutine nur, solange sie in einer Operation wartet. Eine Verbindung, die gerade zustande kam, oder ein Completion Handler, der das Wiederverbinden erst starten will, bemerkt es nicht. (b) Nur ein Zähler. Die Coroutine bemerkte erst nach der Wartezeit oder dem Verbindungsversuch, dass sie überflüssig ist, womöglich nach `max_retry_delay`. (c) Beides.],
  wahl: [(c). Das Signal, an den Cancellation Slot der Coroutine gebunden, beendet Warten und Verbinden sofort. Den Zähler `generation_` erhöht jedes `stop_reconnecting`; wer eine Entscheidung trifft, vergleicht ihn mit dem Stand, den er beim Start kannte: der Completion Handler der Sitzung, bevor er wiederverbindet, und die Coroutine nach dem Warten, nach einer neuen Verbindung und nach einem Fehlschlag. Das Signal hält der Completion Handler der Coroutine am Leben, solange sie seinen Slot benutzt.],
  beleg: [#ort("src/client.cpp", "void client_impl::stop_reconnecting() {"). Tests: „clients connect again when their connection fails“, „closing a client stops it from connecting again“, „clients do not connect again over streams they were given“.],
)

== Prozeduren auf dem Client <kap-client-prozeduren>

Ein Client kann selbst Prozeduren anbieten, die der Server über seinen Peer aufruft (@kap-peer-rueckruf). Er registriert sie mit `add_procedure` wie ein Server, mit derselben Typlöschung (@kap-server-typloeschung), und zwar bevor er sich verbindet. `async_connect` und `attach` rufen dafür `freeze_handlers()` auf: Unter `handlers_mutex_` kommen die eingebauten Prozeduren hinzu, also `remote.procedures` (@kap-server-introspektion), und die Tabelle wandert in einen `std::shared_ptr<const handler_table>`, den jede Sitzung des Clients bekommt. Danach ist sie unveränderlich, und die Sitzungen lesen sie ohne Lock. Ein späteres `add_procedure` wirft `std::logic_error`, ebenso ein doppelter Name („clients reject procedures added after connecting“, „clients reject a procedure registered twice“).

== Benachrichtigen, schließen, blockieren

#auszug("src/client.cpp", "void client_impl::notify(outgoing_message notification) {")

#auszug("src/client.cpp", "void client_impl::close() {", markiert: ("call->abort();",))

`notify` und `close` laufen nicht als Operation, sondern mit `dispatch` auf dem Strand: sofort, wenn der Aufrufer schon dort läuft, sonst in der Warteschlange. Beide halten mit `shared_from_this()` die Implementierung am Leben. Eine Benachrichtigung auf einem Client ohne Verbindung geht stillschweigend verloren, wie es die Spezifikation für Benachrichtigungen vorsieht: kein Ergebnis, keine Fehlermeldung.

`close` beendet das Wiederverbinden, zählt `closes_` hoch, beendet das Warten der Aufrufe in `retrying_` und schließt die Sitzung. Deren Leseschleife endet mit `operation_aborted`, und die wartenden Aufrufe scheitern mit diesem Code („closing the client fails pending calls“). Die Schleife über `retrying_` darf laufen, obwohl sich die Aufrufe dort austragen: `abort()` bricht nur den Timer ab, und die Aufrufe laufen erst danach auf dem Strand weiter, wo sie sich selbst austragen (@kap-nebenlaeufigkeit-fail). Der Destruktor von `client` ruft `close()` auf.

Das blockierende `call` ist `async_call` mit `use_future` und `get()`:

#auszug("include/remote/client.h", "Result client::call(invocation<Result> call) {", zeilen: 3)

#vorsicht[`call()` darf nicht auf einem Thread laufen, der den `io_context` betreibt. Der Thread blockiert in `get()`, und niemand führt mehr die Schritte aus, die das Future erfüllen würden. Betreibt nur dieser eine Thread den `io_context`, ist das ein sicherer Deadlock.]

Streams öffnet der Client mit `open`, das kein Ergebnis abwartet, sondern ein `stream<T>` zurückgibt, aus dem der Aufrufer liest (@kap-streams-leser). `async_call` verweigert Stream-Prozeduren schon beim Übersetzen mit einem `static_assert`.

#fragen(
  [Welche Aufgaben hat der Client in 0.4.0 an die Sitzung abgegeben, und welche sind ihm geblieben?],
  [Warum ist `async_call` eine mit `async_compose` zusammengesetzte Operation und keine Coroutine mehr?],
  [Wo läuft die Operation `self` beim Start und wo zum Abschluss, warum nie auf dem Strand, und wie kommt sie trotzdem auf den Strand und zurück?],
  [Wozu zählt der Zustand die weitergeleiteten Abbrüche, und was tut `finish`, wenn einer noch nicht gelaufen ist?],
  [Warum hält `return_step` Arbeit auf dem Executor des Handlers, obwohl der Zustand das schon tut?],
  [Wie unterscheidet `end_wait` eine Antwort, eine abgelaufene Frist, einen Abbruch und das Ende der Wartezeit vor einem erneuten Senden?],
  [Unter welchen Bedingungen sendet der Client einen Aufruf erneut, und warum nicht nach jeder Zeitüberschreitung?],
  [Wozu braucht das Wiederverbinden einen Generationszähler und ein Abbruchsignal?],
)
