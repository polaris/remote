#import "../../vorlage.typ": *

// Ein Objekt aus zwei Feldern für @abb-unique-function: der Puffer und der Zeiger auf die Tabelle.
#let objekt(links, rechts) = table(
  columns: (46mm, 16mm),
  inset: 6pt,
  stroke: 0.6pt + farbe.api,
  align: center + horizon,
  fill: (x, y) => if x == 0 { hell(farbe.api) } else { hell(farbe.hinter) },
  klein(links), klein(rechts),
)

= Der Server <kap-server>

Der Server nimmt Verbindungen an und bedient sie. Bis Version 0.3.0 tat er dafür alles selbst: Er las die Anfragen, rief die Handler, schickte die Antworten und führte Benachrichtigungen aus. Das erledigt seit 0.4.0 die Sitzung, auf Client und Server mit demselben Code (@kap-sitzung-eingehend). Dem Server bleibt, was nur er hat:

- *Prozeduren registrieren.* Ein Handler beliebigen Typs wird zu einem Eintrag der Handler-Tabelle. Diese Typlöschung steht in `detail/handler.h`; der Client benutzt sie genauso.
- *Verbindungen annehmen und bedienen.* Jede angenommene TCP-Verbindung und jeder übergebene Bytestrom bekommt eine Sitzung auf einem eigenen Strand (`server.cpp`).
- *Stoppen.* Sofort mit `stop` oder geordnet mit `async_stop`, das die Verbindungen auslaufen lässt.

Auf der Typlöschung bauen zwei Neuerungen von 0.4.0 auf: Jede Seite sagt auf Anfrage, welche Prozeduren sie anbietet (Introspektion), und ein synchroner Handler kann auf einem Executor seiner Wahl laufen statt auf dem Strand seiner Verbindung.

== Der Zustand

#auszug("src/server.cpp", "    const boost::asio::any_io_executor executor_;", bis: "    boost::asio::steady_timer sessions_ended_;")

#figure(
  table(
    columns: (auto, 1fr, 4.2cm),
    table.header[Mitglied][Inhalt][Geschützt durch],
    [`executor_`], [Der Executor, den der Nutzer übergab. Jede Sitzung bekommt einen neuen Strand darauf.], [unveränderlich],
    [`strand_`], [Der Strand des Servers. Auf ihm laufen der Acceptor, die Annahmeschleife und die Coroutinen von `async_stop`.], [unveränderlich],
    [`options_`], [Die Einstellungen, die jede Sitzung bekommt.], [unveränderlich],
    [`acceptor_`, `local_endpoint_`], [Der lauschende Socket und seine Adresse; leer bei einem Server ohne Endpunkt.], [Strand des Servers; die Adresse steht nach dem Konstruktor fest],
    [`started_`], [Ob `start()` lief.], [atomar],
    [`handlers_`, `shared_handlers_`], [Die Handler-Tabelle: bis zum Start veränderlich, dann eingefroren und von allen Sitzungen geteilt.], [nur vor dem Start geschrieben],
    [`stopped_`, `sessions_`], [Ob der Server gestoppt wurde; die lebenden Sitzungen, schwach gehalten, mit ihrer Adresse als Schlüssel.], [`mutex_`],
    [`sessions_ended_`], [Ein Timer als Signal: Er weckt `async_stop`, wenn die letzte Sitzung endet.], [Strand des Servers],
  ),
  caption: [Der Zustand von `server_impl`.],
) <tab-server-zustand>

Der Client braucht einen Mutex nur für seine Handler-Tabelle, bis sie eingefroren ist (@kap-client-zustand). Der Server braucht einen für seine Sitzungen. `sessions_` berühren fünf Stellen auf verschiedenen Executoren: die Annahmeschleife auf dem Strand des Servers, `serve()` auf irgendeinem Thread, der Completion Handler jeder Sitzung auf deren Strand, `stop()` auf irgendeinem Thread und `async_stop` auf dem Strand des Servers. Kein einzelner Strand deckt das ab. `stopped_` gehört dazu, weil es zusammen mit dem Eintragen geprüft wird (@kap-server-annehmen). Der Lock wird nur kurz gehalten und liegt nicht im Weg eines Aufrufs: Ein Aufruf berührt nur seine Sitzung und deren Strand.

Der Server besitzt seine Sitzungen nicht. `sessions_` hält sie als `std::weak_ptr`; am Leben hält eine Sitzung ihre Coroutine `run` mit deren Completion Handler (@kap-architektur-objekte). Der Schlüssel, die Adresse der Sitzung, wird nur zum Austragen gebraucht.

== Bauen und binden

#auszug("src/server.cpp", "server::server(const executor_type &executor, const boost::asio::ip::tcp::endpoint &endpoint, const options &opts)", zeilen: 8)

#auszug("src/server.cpp", "    void listen(const boost::asio::ip::tcp::endpoint &endpoint) {")

Mit einem Endpunkt bindet der Konstruktor sofort und lauscht, nimmt aber noch nichts an. Fehler wie „Adresse belegt“ kommen so als Ausnahme aus dem Konstruktor und nicht später aus einer Coroutine, in der sie niemand fängt. Port 0 wählt einen freien Port, `local_endpoint()` sagt, welchen; die Tests nutzen das, damit sie nie um einen festen Port konkurrieren. `reuse_address` setzt auch Asios eigener Konstruktor eines Acceptors mit Endpunkt. Ein Server, der neu startet, bekommt damit seinen Port wieder, auch wenn Verbindungen seines Vorgängers noch im Zustand `TIME_WAIT` stehen.

Ohne Endpunkt lauscht der Server nicht. Er hat keinen Acceptor und bedient nur die Bytestreams, die er mit `serve()` bekommt (@kap-server-serve); `local_endpoint()` wirft dann `std::logic_error`. Den Acceptor legt `listen` auf den Strand des Servers, und dorthin geht später auch das Schließen (#ort("src/server.cpp", "    void close_acceptor() {")): Ein Acceptor ist so wenig threadsicher wie ein Socket.

== Prozeduren registrieren: die Typlöschung <kap-server-typloeschung>

Die Handler-Tabelle muss Handler beliebiger Typen aufnehmen: Lambdas mit und ohne Captures, Funktionszeiger, Funktionsobjekte, synchron und asynchron, mit und ohne Kontext, mit beliebigen Argument- und Ergebnistypen, für Aufrufe und für Streams. Sie speichert deshalb einen einzigen Typ:

#auszug("include/remote/detail/handler.h", "using procedure_handler =", davor: 4, zeilen: 2)

Ein Eintrag nimmt den Kontext des Aufrufs (@kap-peer-kontext) und das Array der Parameter als msgpack-Objekt und liefert ein Awaitable, das den Handler ausführt und sein Ergebnis serialisiert. Für die Sitzung sehen damit alle Handler gleich aus: Sie sucht den Eintrag unter dem Namen der Prozedur, ruft ihn auf, wartet auf das Awaitable und schickt die Bytes als Nutzlast der Antwort (@kap-sitzung-eingehend). Was vom Typ des Handlers abhängt, steckt im Eintrag. `add_procedure` lässt ihn bauen:

#auszug("include/remote/server.h", "void server::add_procedure(const procedure<Name, Result(Args...), Properties...> &proc, Handler handler) {", davor: 2, zeilen: 10, markiert: ("reserved_name",))

Beide Überladungen prüfen beim Übersetzen, ob der Handler passt (`requires`), lassen den Eintrag von `make_handler` bauen oder, mit einem Executor, von `make_handler_on` (@kap-server-executor), und geben ihn an `add_handler`. `add_handler` ist keine Vorlage und steht in `server.cpp`. Was für jeden Handler neu übersetzt wird, bleibt so klein, und es entsteht dort, wo `add_procedure` aufgerufen wird. Der Client registriert seine Prozeduren auf dieselbe Weise (@kap-client-prozeduren).

=== Die Tabelle

#auszug("include/remote/detail/handler.h", "struct transparent_string_hash {", davor: 2, zeilen: 11)

Der Schlüssel ist ein `std::string`, aber Hash und Vergleich sind transparent: `is_transparent` und `std::equal_to<>` erlauben `find` mit einem `std::string_view`, ohne dass dafür ein `std::string` entsteht (heterogene Suche, seit C++20 auch in ungeordneten Containern). Die Sitzung sucht mit dem Namen, wie ihn `parse_message` liefert: als `std::string_view` in den Speicher der empfangenen Nachricht (@kap-protokoll-zerlegen). Eine Suche kostet einen Hash und einen Vergleich, keine Allokation.

=== Der Eintrag: `make_handler`

#auszug("include/remote/detail/handler.h", "procedure_handler make_handler(Handler handler) {", davor: 2, markiert: ("convert_arguments<arguments>(params)",))

- *`std::tuple<std::decay_t<Args>...>`.* Die Signatur der Prozedur darf `const std::string &` enthalten. Umgewandelt wird aber in Werte, hier `std::string`; auf ein Element von `params` kann keine Referenz zeigen.
- *Das Lambda hält den Handler selbst.* Es übernimmt ihn mit `std::move` und ist `mutable`, damit es ihn als nicht konstant aufrufen kann: Ein Handler mit eigenem Zustand darf ihn ändern. Bis 0.3.0 lag jeder Handler in einem `std::shared_ptr`, weil `std::function` ein kopierbares Funktionsobjekt verlangt. Eine `unique_function` verlangt das nicht (weiter unten).
- *Sofort umwandeln.* Das Lambda ruft `convert_arguments`, bevor es die Coroutine zurückgibt. Ein Fehler beim Umwandeln wird so zu `invalid_arguments`, bevor der Handler läuft, wie der Kommentar sagt; bei einem Handler mit Executor geschieht das auf dem Strand, ohne Umweg über den Executor. Die Coroutine bekommt nur noch Werte: das Tupel per Wert und zwei Zeiger.
- *Zeiger auf Handler und Kontext.* Der Handler liegt in der Handler-Tabelle, die sich nicht ändert, solange Verbindungen sie benutzen, und die jeden Aufruf überlebt. Der Kontext gehört zum Aufruf und überlebt das Awaitable (Kommentar über `invoke`; zur Lebensdauer von Parametern einer Coroutine @kap-lebensdauer-coroutinen).
- *Streams.* Für eine Stream-Prozedur setzt `make_handler` `invoke_stream` ein, das die Elemente des Generators sendet (@kap-streams-schreiber).

#auszug("include/remote/detail/handler.h", "Tuple convert_arguments(const msgpack::object &params) {", davor: 1)

Die Zahl der Elemente prüft `convert_arguments` selbst. msgpack wandelt ein Array in ein Tupel um, ohne die Länge zu vergleichen: Fehlende Elemente blieben auf ihrem Vorgabewert, überzählige würden übergangen. Ruft eine andere Implementierung oder ein Client mit einer abweichenden Deklaration `add` mit nur einem Argument auf, liefe der Handler sonst mit `b = 0`. Einen falschen Typ meldet msgpack mit `type_error`. Beide Fälle werden zu `invalid_arguments` mit einer Meldung, die beim Aufrufer ankommt: „expected 2 argument(s)“ oder „argument type mismatch“ (Test „arguments that do not match the handler are reported“).

=== Mit oder ohne Kontext: `call_handler`

#auszug("include/remote/detail/handler.h", "decltype(auto) call_handler(Handler &handler, [[maybe_unused]] context &ctx, std::tuple<Values...> &&arguments) {", davor: 3)

`call_handler` ruft den Handler ohne Kontext, wenn das geht, und sonst mit dem Kontext als erstem Argument. Die Wahl trifft `if constexpr` beim Übersetzen, aus der Signatur des Handlers; zur Laufzeit gibt es keinen Zweig. `ctx` ist `[[maybe_unused]]`, weil der erste Zweig ihn nicht braucht. Ein Handler, der beides annimmt, etwa ein Lambda mit `auto &&...`, bekommt keinen Kontext (@kap-peer-kontext). Die Argumente gibt `call_handler` mit `std::move` aus dem Tupel weiter: Ein Parameter `std::string` bekommt den String verschoben, ein Parameter `const std::string &` eine Referenz auf das Element im Tupel.

=== Vier Fälle in einer Coroutine: `invoke`

#auszug("include/remote/detail/handler.h", "boost::asio::awaitable<msgpack::sbuffer> invoke(Handler *handler, context *ctx, Tuple arguments) {", davor: 3)

`invoke` deckt mit `if constexpr` vier Fälle ab: Ergebnis `void` oder nicht, mal Handler synchron oder asynchron. Ob ein Handler asynchron ist, erkennt das Merkmal `is_awaitable`, eine Spezialisierung auf `boost::asio::awaitable<T, Executor>`. Der verworfene Zweig eines `if constexpr` wird in einer Vorlage nicht instanziiert; ein `co_await` auf dem Ergebnis eines synchronen Handlers wird deshalb nie übersetzt. Bei `void` packt `invoke` ein `nil`, denn die Antwort zeigt dem Aufrufer, dass der Aufruf fertig ist. Sonst wandelt `const Result result = …` den Wert des Handlers in den Ergebnistyp der Prozedur um, etwa ein `short` in ein `int`, bevor er gepackt wird.

Das Tupel kommt per Wert. Die Argumente liegen damit im Rahmen der Coroutine und leben, bis sie fertig ist; ein asynchroner Handler mit einem Parameter `const std::string &` behält seine Referenz über jedes `co_await` hinweg. Die Ausnahmen eines Handlers fängt erst die Sitzung und macht daraus `procedure_failed` mit der Meldung von `what()` (@kap-sitzung-eingehend). @abb-typloeschung fasst den Weg zusammen.

#figure(
  diagram(
    spacing: (14mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, -0.9), text(weight: "bold", size: 8.5pt)[Beim Registrieren, vor dem Start], stroke: none),
    node((1, -0.9), text(weight: "bold", size: 8.5pt)[Bei jedem Aufruf, auf dem Strand], stroke: none),
    node((0, 0), align(center)[Handler des Nutzers \ #klein[`[](int a, int b) { return a + b; }`]], name: <h>, fill: hell(farbe.nutzer), width: 54mm),
    node((0, 1), align(center)[`make_handler<int, int, int>` \ #klein[mit Executor: `make_handler_on`]], name: <mh>, fill: hell(farbe.api), width: 54mm),
    node((0, 2), align(center)[Lambda, das den Handler hält \ #klein[`(context &ctx, const msgpack::object &params)`]], name: <l>, fill: hell(farbe.api), width: 54mm),
    node((0, 3), align(center)[`procedure_handler` \ #klein[eine `unique_function`, in `handlers_` unter `"add"`]], name: <ph>, fill: hell(farbe.server), width: 54mm),
    node((0, 4), align(center)[`start()` \ #klein[`remote.procedures` dazu; eingefroren als \ `shared_ptr<const handler_table>`]], name: <st>, fill: hell(farbe.server), width: 54mm),
    node((1, 0), align(center)[`serve_request` der Sitzung \ #klein[`find(method)` mit einem `std::string_view`]], name: <f>, fill: hell(farbe.sitzung), width: 56mm),
    node((1, 1), align(center)[Eintrag aufrufen: `convert_arguments` \ #klein[`[1, 2]` → `std::tuple<int, int>`, sonst `invalid_arguments`]], name: <ca>, fill: hell(farbe.protokoll), width: 56mm),
    node((1, 2), align(center)[Coroutine `invoke<int>` \ #klein[mit Executor: `invoke_on`, per `co_spawn` dorthin]], name: <inv>, fill: hell(farbe.protokoll), width: 56mm),
    node((1, 3), align(center)[`call_handler` \ #klein[ohne oder mit Kontext; `co_await` bei einem Awaitable]], name: <ch>, fill: hell(farbe.nutzer), width: 56mm),
    node((1, 4), align(center)[`msgpack::sbuffer` mit der `3` \ #klein[die Nutzlast der Antwort]], name: <sb>, fill: hell(farbe.sitzung), width: 56mm),
    edge(<h>, <mh>, "-|>"),
    edge(<mh>, <l>, "-|>", klein[baut], label-side: left),
    edge(<l>, <ph>, "-|>", klein[gespeichert als], label-side: left),
    edge(<ph>, <st>, "-|>"),
    edge(<st>, (0.5, 4), (0.5, 0), <f>, "--|>"),
    edge(<f>, <ca>, "-|>"),
    edge(<ca>, <inv>, "-|>", klein[gibt zurück], label-side: left),
    edge(<inv>, <ch>, "-|>", klein[`co_await`], label-side: left),
    edge(<ch>, <sb>, "-|>", klein[packt], label-side: left),
  ),
  caption: [Die Typlöschung. Links entsteht beim Registrieren aus dem Handler des Nutzers ein Eintrag der Handler-Tabelle; alles, was vom Typ des Handlers abhängt, steckt in ihm. Rechts benutzt die Sitzung den Eintrag bei jedem Aufruf, ohne den Typ zu kennen. Die gestrichelte Linie: Alle Sitzungen suchen in derselben eingefrorenen Tabelle.],
) <abb-typloeschung>

#erklaeren[Die Handler-Tabelle speichert für jede Prozedur eine Funktion desselben Typs: Sie nimmt den Kontext und die Parameter als msgpack-Objekt und liefert ein Awaitable mit dem serialisierten Ergebnis. `make_handler` baut sie aus dem Handler des Nutzers, als Lambda, das den Handler hält, die Argumente sofort umwandelt und eine Coroutine zurückgibt, die den Handler ruft und sein Ergebnis packt. Alles Typabhängige steckt in diesem Lambda; die Sitzung kennt nur die einheitliche Funktion.]

=== `unique_function` statt `std::function`

#auszug("include/remote/detail/unique_function.h", "class unique_function<R(Args...)> {", davor: 11, zeilen: 6)

#auszug("include/remote/detail/unique_function.h", "    unique_function(F &&f) {", davor: 3)

`unique_function` besteht aus einem Puffer von drei Zeigern und einem Zeiger auf eine Tabelle von Funktionen. Ein Funktionsobjekt, das in den Puffer passt, nicht stärker ausgerichtet ist als `std::max_align_t` und sich ohne Ausnahme verschieben lässt, legt der Konstruktor mit Placement-`new` in den Puffer. Ein anderes legt er mit `new` auf den Heap und merkt sich im Puffer nur den Zeiger. Die Tabelle gehört zum gespeicherten Typ: `inline_vtable<T>` oder `heap_vtable<T>`, je eine konstante Tabelle mit `invoke`, `move` und `destroy` (#ort("include/remote/detail/unique_function.h", "    struct vtable {")). Das ist, was eine Tabelle virtueller Funktionen wäre, ohne dass das Funktionsobjekt von einer Basisklasse erben muss (@abb-unique-function).

Die Bedingung, sich ohne Ausnahme verschieben zu lassen, hat ihren Grund im Verschiebekonstruktor der Hülle: Er ist `noexcept` und verschiebt ein Funktionsobjekt im Puffer mit. Eines auf dem Heap verschiebt er gar nicht, nur dessen Zeiger. Ein Eintrag von `make_handler` für ein Lambda ohne Captures, einen Funktionszeiger oder ein Lambda, das einen `std::shared_ptr` fängt, passt in den Puffer. Ein Eintrag von `make_handler_on` liegt dagegen immer auf dem Heap, denn schon der `any_io_executor`, den er hält, ist größer als drei Zeiger.

Der Aufrufoperator ist `const`, ruft das Funktionsobjekt aber als nicht konstant, wie `std::function`; der Puffer ist dafür `mutable`. Die Sitzung sieht die Tabelle nur als `const handler_table` und kann trotzdem einen Eintrag aufrufen, dessen Lambda `mutable` ist. Daraus folgt auch: Alle Sitzungen teilen sich die Tabelle, also kann derselbe Handler gleichzeitig für mehrere Verbindungen laufen, wenn mehrere Threads den `io_context` betreiben. Ein Handler mit eigenem Zustand muss das aushalten (@kap-nebenlaeufigkeit-kvstore). Zwei Eigenheiten verdankt der Code MSVC: Die Tabellen entstehen über einen `constexpr`-Konstruktor statt über Designated Initializers, und ihre Funktionen sind statische Memberfunktionen statt Lambdas; die Kommentare im Code nennen die Gründe (@kap-techniken).

#figure(
  diagram(
    spacing: (8mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 2pt,
    edge-stroke: 0.8pt,
    node((-1, 0), align(right, klein[*Im Puffer:* höchstens drei Zeiger groß, \ ohne Ausnahme verschiebbar]), stroke: none),
    node((0, 0), objekt([`storage_`: das Funktionsobjekt `T`], [`vtable_`]), name: <o1>, stroke: none, inset: 0pt),
    node((1, 0), align(center)[`inline_vtable<T>` \ #klein[`invoke`, `move`, `destroy`]], name: <t1>, fill: hell(farbe.hinter), width: 34mm),
    node((-1, 1), align(right, klein[*Auf dem Heap:* alle anderen]), stroke: none),
    node((0, 1), objekt([`storage_`: ein Zeiger `T *`], [`vtable_`]), name: <o2>, stroke: none, inset: 0pt),
    node((1, 1), align(center)[`heap_vtable<T>` \ #klein[`invoke`, `move`, `destroy`]], name: <t2>, fill: hell(farbe.hinter), width: 34mm),
    node((0, 2), align(center)[das Funktionsobjekt `T` \ #klein[von `new T` angelegt]], name: <h2>, fill: hell(farbe.api), width: 40mm),
    edge(<o1>, <t1>, "-|>"),
    edge(<o2>, <t2>, "-|>"),
    edge(<o2>, <h2>, "-|>"),
  ),
  caption: [Zwei Arten, ein Funktionsobjekt zu speichern. `storage_` ist ein Puffer von drei Zeigern, auf einem 64-Bit-System 24 Byte; `vtable_` zeigt auf eine konstante Tabelle mit den drei Funktionen für den gespeicherten Typ. Liegt das Funktionsobjekt auf dem Heap, verschiebt `move` nur den Zeiger.],
) <abb-unique-function>

#entscheidung(
  [`unique_function` statt `std::function`],
  lage: [`std::function` verlangt ein kopierbares Funktionsobjekt. Ein Handler, der etwa einen `std::unique_ptr` fängt, ist es nicht. Bis 0.3.0 legte `add_procedure` deshalb jeden Handler in einen `std::shared_ptr`: eine Allokation und eine Indirektion mehr je Handler, zusätzlich zu der, die `std::function` selbst für große Funktionsobjekte braucht.],
  optionen: [(a) Bei `std::function` mit `std::shared_ptr` bleiben. (b) `std::move_only_function`, die genau das kann. Sie gibt es erst in C++23, `remote` ist eine Bibliothek für C++20. (c) Eine eigene kleine Hülle für Funktionsobjekte, die sich nur verschieben lassen.],
  wahl: [(c). `unique_function` hält den Handler selbst, ohne `std::shared_ptr`, und ein Funktionsobjekt bis drei Zeiger braucht gar keine eigene Allokation (Commit 491ba05). Dass sich die Hülle und damit die Handler-Tabelle nicht kopieren lassen, kostet nichts: Die Tabelle wird beim Start ohnehin in einen `std::shared_ptr<const handler_table>` verschoben.],
  beleg: [#ort("include/remote/detail/unique_function.h", "class unique_function<R(Args...)> {"). Tests: „unique_function calls the callable it holds“, „unique_function calls the callable as non-const“, „unique_function holds callables that cannot be copied“, „unique_function destroys its callable exactly once“.],
)

=== Was der Compiler prüft

#auszug("include/remote/detail/handler.h", "/// Holds if Handler can be called with the values and returns the result, or an awaitable of", bis: "|| detail::callable_for<Handler, Result, context &, std::decay_t<Args>...>;")

#auszug("include/remote/detail/handler.h", "concept synchronous_handler_for =", davor: 3, zeilen: 3)

#auszug("include/remote/procedure.h", "constexpr bool reserved_name(std::string_view name) noexcept {", davor: 3)

`handler_for` hält, wenn sich der Handler mit den Argumenten als Werten aufrufen lässt, ohne oder mit `context &` davor, und sein Ergebnis die Prozedur bedient. Ein Awaitable packt `callable_for` dafür aus (`awaitable_value`), und `serves_result` entscheidet: Der Wert muss in den Ergebnistyp konvertierbar sein; bei `void` wird er ignoriert; eine Stream-Prozedur bedient nur ein `generator<U>`, dessen Elemente konvertierbar sind (@kap-streams-generator). `synchronous_handler_for` verlangt zusätzlich, dass der Handler kein Awaitable liefert; nur solche Handler nehmen einen Executor (@kap-server-executor). `reserved_name` schließt die Namen der Bibliothek aus, also alle, die mit „remote.“ beginnen (@kap-protokoll-erweiterungen). Der Name ist ein Template-Argument der Prozedur, deshalb lässt sich das beim Übersetzen auswerten. @tab-constraints zeigt Beispiele aus den Tests.

#figure(
  table(
    columns: (auto, 1fr, 1fr),
    table.header[Concept][passt][passt nicht],
    [`handler_for` für `int(int, int)`], [`int(*)(int, int)`; `short(*)(int, int)`, denn `short` wird zu `int`; `awaitable<int>(*)(int, int)`; `int(*)(context &, int, int)` und `int(*)(const context &, int, int)`], [`std::string(*)(int, int)`: Ergebnis nicht konvertierbar; `int(*)(int)`: zu wenige Parameter; `int(*)(int, context &, int)`: Kontext nicht zuerst; `int(*)(context, int, int)`: ein Kontext lässt sich nicht kopieren],
    [`handler_for` für `void(const std::string &)`], [`int(*)(const std::string &)`: das Ergebnis wird ignoriert], [],
    [`handler_for` für `stream<int>(int)`], [`generator<int>(*)(int)`, `generator<short>(*)(int)`, `awaitable<generator<int>>(*)(int)`], [`generator<std::string>(*)(int)`, `std::vector<int>(*)(int)`, `int(*)(int)`],
    [`synchronous_handler_for`], [`int(*)(int, int)`, `void(*)()`, `generator<int>(*)(int)`], [`awaitable<int>(*)(int, int)`, `awaitable<generator<int>>(*)(int)`],
    [`!reserved_name`], [`"remote"`, `"remotely.ping"`], [`"remote.ping"`, `"remote.procedures"`],
  ),
  caption: [Was die Constraints von `add_procedure` annehmen, mit Beispielen aus `test_procedure.cpp` und `test_introspection.cpp`.],
) <tab-constraints>

#entscheidung(
  [Constraints statt `static_assert`],
  lage: [`add_procedure` soll unpassende Handler und reservierte Namen beim Übersetzen zurückweisen. Bis 0.3.0 prüften zwei `static_assert` im Rumpf, ob der Handler passt.],
  optionen: [(a) `static_assert` im Rumpf. Ein Test kann dann nicht fragen, ob ein Aufruf übersetzen würde, denn ein fehlschlagendes `static_assert` bricht das Übersetzen ab. (b) Constraints mit `requires` an der Deklaration. Für einen unpassenden Handler gibt es die Überladung dann nicht, und ein `requires`-Ausdruck in einem Concept kann das abfragen.],
  wahl: [(b), damit die Tests es mit einem Concept prüfen können (Commits 1737d93 für `handler_for`, 19e59b9 für `reserved_name`). `test_procedure.cpp` definiert dafür die Concepts `registrable`, `registrable_on_executor` und `registrable_on_client` und prüft mit `static_assert`, dass Handler, die nicht passen, und Namen wie `"remote.ping"` abgewiesen werden, `"remote"` und `"remotely.ping"` aber nicht. Den reservierten Präfix gibt es, weil die Sitzung `remote.cancel`, `remote.credit` und `remote.item` als Benachrichtigungen selbst behandelt: Eine Prozedur namens `remote.cancel` wäre nie als Benachrichtigung bei ihrem Handler angekommen.],
  beleg: [#ort("include/remote/server.h", "    requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))"), #ort("tests/test_procedure.cpp", "concept registrable ="); die `static_assert` am Ende von `test_procedure.cpp` und am Anfang von `test_introspection.cpp`.],
)

#entscheidung(
  [Registrieren nur vor dem Start],
  lage: [Nach dem Start lesen alle Sitzungen die Handler-Tabelle, auf verschiedenen Strands und womöglich auf verschiedenen Threads.],
  optionen: [(a) Die Tabelle mit einem `std::shared_mutex` schützen: ein Lock in jedem Aufruf. (b) Registrieren nur vor dem Start; danach ist die Tabelle unveränderlich und wird ohne Lock gelesen.],
  wahl: [(b). `start()` verschiebt die Tabelle in einen `std::shared_ptr<const handler_table>`, den jede Sitzung bekommt, und setzt erst danach `started_`. Wer `started_` gesetzt sieht, etwa `serve()` auf einem anderen Thread, sieht auch die fertige Tabelle, denn das Schreiben und Lesen des `std::atomic<bool>` ordnet beides (happens-before). `add_procedure` nach dem Start, ein doppelter Name und ein zweites `start()` werfen `std::logic_error`. Der Client friert seine Tabelle beim ersten Verbinden ebenso ein (@kap-client-prozeduren).],
  beleg: [#ort("src/server.cpp", "    void add_handler(std::string_view name, procedure_handler &&handler) {"), #ort("src/server.cpp", "    void start() {"). Tests: „servers reject a procedure registered twice“, „servers reject procedures added after start“, „servers reject a second start“.],
)

== Introspektion <kap-server-introspektion>

Jeder Client und jeder Server bietet eine Prozedur an, ohne dass jemand sie registriert:

#auszug("include/remote/introspection.h", "/// Lists the procedures that the other side serves", zeilen: 9)

`remote::procedures` liefert die Namen aller Prozeduren einer Seite, sortiert, ihren eigenen eingeschlossen. Ein Werkzeug erfährt so, was ein Server anbietet; der Client des Beispiels hat dafür den Befehl `kv_client <host> <port> procedures`. Ein Server kann umgekehrt über den Peer fragen, welche Rückrufe ein Client bedient (@kap-peer-rueckruf). Den Handler trägt die Bibliothek selbst ein:

#auszug("src/introspection.cpp", "void add_builtin_handlers(handler_table &handlers) {")

`add_builtin_handlers` läuft, wenn eine Seite ihre eigenen Prozeduren beisammen hat: beim Server in `start()`, beim Client in `freeze_handlers()`. Danach ändert sich die Tabelle nicht mehr. Deshalb sammelt die Funktion die Namen einmal, nimmt den eigenen dazu, sortiert sie und registriert einen Handler, der eine Kopie der Liste zurückgibt. Er entsteht mit `make_handler`, auf demselben Weg wie jeder Handler eines Nutzers. Für die Sitzung ist `remote.procedures` damit ein Eintrag wie jeder andere: suchen, aufrufen, warten, antworten. `try_emplace` überschreibt nichts, und es gibt nichts zu überschreiben, denn `reserved_name` hält Nutzer von diesem Namen fern. Die Prozedur ist als `idempotent` deklariert; ein Client mit `max_attempts` sendet den Aufruf also auch nach einer Zeitüberschreitung erneut (@kap-client-wiederholen).

#entscheidung(
  [Introspektion über die eigene API],
  lage: [Ein Werkzeug oder die Gegenseite soll erfahren können, welche Prozeduren eine Seite anbietet.],
  optionen: [(a) Eine eigene Nachricht oder ein Sonderfall in der Sitzung, der die Frage beantwortet. (b) Eine gewöhnliche Prozedur unter einem reservierten Namen, die die Bibliothek registriert wie jede andere.],
  wahl: [(b). Gefragt wird mit `async_call(remote::procedures())`, typisiert, mit Frist und Wiederholung. Bedient wird die Frage über die Handler-Tabelle mit einem Eintrag von `make_handler`; die Sitzung braucht keinen Sonderfall (Commit 13363e0). Auf der Leitung ist es ein gewöhnlicher Aufruf, den jede msgpack-rpc-Implementierung stellen kann.],
  beleg: [#ort("src/introspection.cpp", "void add_builtin_handlers(handler_table &handlers) {"). Tests: „servers list the procedures they serve“ (mit einem Handler auf einem Executor und einem Stream: `add`, `count`, `remote.procedures`, `version`), „servers without procedures of their own list the built-in one“, „clients list the procedures they serve to their server“.],
)

== Verbindungen annehmen <kap-server-annehmen>

#auszug("src/server.cpp", "    void start() {", markiert: ("add_builtin_handlers(handlers_);", "started_ = true;"))

`start()` vervollständigt die Tabelle um die eingebauten Prozeduren, friert sie ein und setzt `started_` als Letztes; der Kommentar sagt, warum: Sobald `serve()` auf einem anderen Thread `started_` sieht, darf es Sitzungen anlegen, und die brauchen die fertige Tabelle. Hat der Server einen Acceptor, startet `start()` die Annahmeschleife auf dessen Executor, dem Strand des Servers:

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> accept(std::shared_ptr<server_impl> self) {", markiert: ("async_accept(self->executor_", "disable_nagle(socket);", "add_session("))

- `async_accept(self->executor_, …)` gibt dem neuen Socket den Executor des Servers, nicht den Strand des Acceptors. Den Strand der Verbindung legt erst `add_session` an.
- `operation_aborted` heißt: `stop()` oder `async_stop` hat den Acceptor geschlossen. Die Schleife endet.
- Jeder andere Fehler ist meist ein Mangel an Dateideskriptoren (`EMFILE`). Die Schleife wartet dann 100 ms, statt in einer engen Schleife immer wieder zu scheitern, bis Verbindungen geschlossen werden.
- `TCP_NODELAY` setzt jetzt, wer den Socket anlegt, hier wie im Client mit `disable_nagle` aus `detail/tcp.h`; die Verbindung kennt nur einen Bytestrom (@kap-verbindung-strom). Scheitert es, ist das kein Fehler: Die Gegenseite hat dann schon aufgelegt, und das meldet der erste Lesevorgang.
- Gibt `add_session` `false` zurück, wurde der Server inzwischen gestoppt, und die Schleife endet.

#auszug("src/server.cpp", "    bool add_session(any_stream stream) {", davor: 2, markiert: ("if (stopped_) {", "sessions_.emplace(s.get(), s);", "[self = shared_from_this(), s]"))

+ *Eine Sitzung auf einem neuen Strand.* Jede Verbindung bekommt einen eigenen Strand aus dem Executor des Servers, die geteilte Handler-Tabelle und die Optionen. Verschiedene Verbindungen laufen damit parallel, wenn mehrere Threads den `io_context` betreiben (@kap-nebenlaeufigkeit).
+ *Unter dem Mutex: gestoppt?* Die Prüfung schließt einen Wettlauf. Kommt eine Verbindung an oder ruft jemand `serve()`, während `stop()` läuft, würde die Sitzung sonst eingetragen, nachdem `stop()` alle Sitzungen geschlossen hat, und bliebe offen. Ist `stopped_` gesetzt, schließt `add_session` sie sofort. Das darf hier geschehen, abseits ihres Strands, weil auf der Sitzung noch keine Operation läuft.
+ *Eintragen.* Schlüssel ist die Adresse der Sitzung, Wert ein `std::weak_ptr`.
+ *`run` starten.* Die Coroutine läuft auf dem Strand der Sitzung, bis die Verbindung endet (@kap-sitzung). Ihr Completion Handler trägt die Sitzung unter dem Mutex aus und prüft dabei, ob sie die letzte nach einem Stopp war; dann weckt er `async_stop` (@kap-server-stopp).

Der Completion Handler hält neben dem Server auch die Sitzung, `s`. Sonst könnte die Sitzung zerstört werden, bevor ihr Handler sie austrägt, und eine neue Sitzung an derselben Adresse entstehen. `emplace` fände den Schlüssel dann noch vor und trüge die neue nicht ein, und das `erase` der alten nähme danach den Schlüssel heraus: Die neue Sitzung stünde in keiner Tabelle, und `stop()` erreichte sie nie.

#merke[Für Sitzungen gibt es im Server nur einen Weg, `add_session`. TCP-Verbindungen aus der Annahmeschleife und Bytestreams aus `serve()` bekommen dieselbe Behandlung: einen neuen Strand, die geteilte Tabelle, den Eintrag unter dem Mutex mit der Prüfung auf `stopped_` und die Coroutine `run`.]

== `serve(stream)` <kap-server-serve>

#auszug("include/remote/server.h", "void server::serve(Stream stream) {", davor: 1)

#auszug("src/server.cpp", "    void serve(any_stream stream) {")

`serve` nimmt jeden Bytestrom, der das Concept `async_stream` erfüllt (@kap-verbindung-strom): einen Unix-Domain-Socket von einem eigenen Acceptor, einen TLS-Strom nach dem Handshake oder ein Ende einer In-Memory-Pipe (@kap-verbindung-pipe). Die Vorlage verpackt ihn als `any_stream` und gibt ihn an `serve_stream`, eine gewöhnliche Funktion der Bibliothek. `serve` ist threadsicher und wirft `std::logic_error`, wenn der Server noch nicht gestartet ist. Einen Strom, der einen gestoppten Server erreicht, schließt `add_session`. Der Strom darf auf einem anderen Executor laufen; seine Handler laufen trotzdem auf einem Strand des Servers. Ein Server ohne Endpunkt bedient nur solche Ströme.

#auszug("tests/test_transport.cpp", "    protocol::acceptor acceptor{io, protocol::endpoint{path.string()}, /*reuse_addr=*/false};", davor: 2, zeilen: 6)

Der Test nimmt den Unix-Domain-Socket mit einem eigenen Acceptor an und übergibt ihn mit `serve`. Den Acceptor legt er ohne `reuse_address` an, das Asios Konstruktor sonst setzt: Damit scheitert `bind` unter Windows, und ein Socket, der an einen Pfad gebunden ist, braucht es nicht. Wie ein Strom zustande kommt, entscheidet also der Nutzer; der Server bedient ihn nur. Tests: „clients and servers talk over a pipe“, „clients and servers talk over Unix domain sockets“, „a server without an endpoint serves only the streams it is given“.

== Handler auf einem Executor <kap-server-executor>

Ein synchroner Handler läuft auf dem Strand seiner Verbindung. Blockiert er oder rechnet er lange, hält er die Verbindung auf und belegt einen Thread des `io_context`. Seit 0.4.0 nimmt `add_procedure` deshalb einen Executor, etwa den eines `boost::asio::thread_pool`, auf dem der Handler stattdessen läuft:

#auszug("include/remote/detail/handler.h", "procedure_handler make_handler_on(boost::asio::any_io_executor executor, Handler handler) {", davor: 2)

#auszug("include/remote/detail/handler.h", "boost::asio::awaitable<msgpack::sbuffer> invoke_on(boost::asio::any_io_executor executor, Handler *handler,", davor: 6)

Der Weg eines Aufrufs (@abb-server-executor):

+ *Umwandeln auf dem Strand.* Die Sitzung ruft den Eintrag wie jeden anderen. Das Lambda wandelt die Argumente sofort um, auf dem Strand; Fehler kommen wie bei jedem Handler als `invalid_arguments` zurück.
+ *Ausführen auf dem Executor.* `invoke_on` startet `invoke` mit `co_spawn` auf dem Executor. Dort läuft der Handler, und dort wird sein Ergebnis gepackt.
+ *Zurück auf den Strand.* Ist `invoke` fertig, setzt `invoke_on` auf seinem eigenen Executor fort, dem Strand, mit dem Ergebnis oder mit der Ausnahme; eine Coroutine setzt immer auf ihrem Executor fort. Die Sitzung schickt die Antwort von dort.

Den Cancellation Slot des Aufrufs gibt `invoke_on` nicht weiter: `bind_cancellation_slot` mit einem leeren Slot trennt die neue Coroutine vom Slot des Aufrufs. Ein synchroner Handler lässt sich ohnehin nicht unterbrechen, und der Slot würde auf dem Strand ausgelöst, während der Handler anderswo läuft; Slots und Signale sind nicht threadsicher. Stattdessen kann der Handler `context::cancelled()` abfragen. Das liest ein `std::atomic<bool>` des Aufrufs, das die Sitzung setzt, wenn der Aufrufer abbricht, aufgibt oder die Verbindung verloren geht (@kap-sitzung-abbruch). Für eine Stream-Prozedur setzt `make_handler_on` `invoke_stream_on` ein: Der Handler und jeder Schritt seines Generators laufen auf dem Executor, gesendet wird vom Strand (@kap-streams-schreiber).

#figure(
  sequenz(
    (([Client], farbe.client), ([Sitzung, Strand], farbe.sitzung), ([Thread-Pool], farbe.nutzer)),
    (
      (0, 1, [`wait_for_release()`]),
      (1, 1, [Argumente umwandeln], farbe.sitzung),
      (1, 2, [`co_spawn(invoke)`]),
      (2, 2, [Handler blockiert, fragt `released` ab], farbe.nutzer),
      (0, 1, [`release()`]),
      (1, 1, [Handler von `release` läuft hier], farbe.sitzung),
      (1, 0, [Antwort auf `release`]),
      (2, 2, [sieht `released`; Ergebnis packen], farbe.nutzer),
      (2, 1, [zurück auf den Strand]),
      (1, 0, [Antwort: `false`]),
    ),
    breite: 5.0,
  ),
  caption: [Der Test „synchronous handlers can run on a thread pool“. `wait_for_release` ist auf dem Thread-Pool registriert und blockiert einen seiner Threads, nicht den Strand. Die Verbindung nimmt deshalb inzwischen den Aufruf von `release` an, das auf dem Strand läuft und `released` setzt.],
) <abb-server-executor>

#vorsicht[Ein Handler auf einem Executor kann gleichzeitig mit sich selbst laufen, auch für Aufrufe derselben Verbindung; er muss threadsicher sein. Der Doku-Kommentar der Klasse `server` nimmt solche Handler deshalb aus, wenn er sagt, dass die Handler einer Verbindung nie gleichzeitig laufen. Und weil das Ergebnis zurück auf den Strand geht, muss ein `thread_pool` nach dem Server zerstört werden und vor dessen Execution Context. Die Testumgebung legt den Pool deshalb vor dem Server an.]

#entscheidung(
  [Nur synchrone Handler bekommen einen Executor],
  lage: [Ein synchroner Handler, der blockiert oder lange rechnet, hält seine Verbindung und ihren Thread auf. Bis 0.3.0 blieb nur, ihn als asynchronen Handler zu schreiben, der die Arbeit selbst an einen Thread-Pool gibt.],
  optionen: [(a) Nichts anbieten; jeder Nutzer schreibt das Weiterreichen selbst. (b) Ein Executor für jeden Handler, auch für asynchrone. (c) Ein Executor nur für synchrone Handler, geprüft mit dem Concept `synchronous_handler_for`.],
  wahl: [(c). Ein Handler, der ein Awaitable liefert, wartet ohnehin, ohne zu blockieren, und kann den Executor selbst wechseln (Commit 826e1bd). Umgewandelt wird weiter auf dem Strand, damit Fehler beim Umwandeln gemeldet werden wie bisher, und geantwortet vom Strand. Den Cancellation Slot bekommt der Handler nicht; er fragt `context::cancelled()` ab.],
  beleg: [#ort("include/remote/server.h", "    requires synchronous_handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))"). Tests: „synchronous handlers can run on a thread pool“, „clients run synchronous handlers on a thread pool too“, „synchronous handlers on a thread pool see that their call was cancelled“, „generators of handlers on an executor of their own run there“.],
)

== Stoppen: `stop` und `async_stop` <kap-server-stopp>

#auszug("src/server.cpp", "    void stop() {")

`stop()` darf von jedem Thread aus aufgerufen werden. Es schließt den Acceptor auf dem Strand des Servers, setzt unter dem Mutex `stopped_` und schließt jede Sitzung, die noch lebt, auf ihrem eigenen Strand. Ihre Leseschleife endet; wartende eigene Aufrufe scheitern, und Handler, die noch laufen, werden abgebrochen, denn ihre Antworten empfängt niemand mehr (@kap-sitzung-ende). Auf der Gegenseite scheitern die Aufrufe, die noch auf eine Antwort warten, mit dem Fehler, mit dem die Verbindung endete, etwa `eof` (Test „stopping the server fails pending calls“). Der gilt als `retryable`, aber nicht als `not_executed`: Erneut gesendet werden nur Aufrufe idempotenter Prozeduren (@kap-client-wiederholen). Der Destruktor von `server` ruft `stop()` auf.

`stop()` wartet auf nichts. Ein Handler, der fast fertig war, verliert seine Antwort. Für ein geordnetes Ende gibt es seit 0.4.0 `async_stop`:

#auszug("include/remote/server.h", "auto server::async_stop(Token &&token) {", davor: 1)

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> stop_gracefully(std::shared_ptr<server_impl> self) {", davor: 1, markiert: ("throw_if_cancelled(false)", "s->drain();", "self->stop();", "sessions_ended_.async_wait"))

`async_stop` startet die Coroutine `stop_gracefully` mit `co_spawn` auf dem Strand des Servers und mit dem Completion Token des Aufrufers; die Signatur ist `void(std::exception_ptr)`. Die Coroutine

+ schaltet `throw_if_cancelled` ab. Sonst würfe nach einem Abbruch ein `co_await` selbst `operation_aborted`, und die Coroutine endete, ohne die übrigen Verbindungen zu schließen. So prüft sie den Abbruch selbst;
+ schließt den Acceptor. Sie läuft auf seinem Strand, also sofort; die Annahmeschleife endet mit `operation_aborted`;
+ setzt unter dem Mutex `stopped_` und lässt jede Sitzung auf ihrem Strand auslaufen: `drain()` lehnt neue Aufrufe mit `shutting_down` ab, lässt die laufenden zu Ende laufen, schreibt ihre Antworten und schließt dann die Verbindung (@kap-sitzung-auslaufen);
+ wartet in einer Schleife: Wurde sie abgebrochen, schließt sie mit `stop()` alle übrigen Verbindungen sofort und endet mit `operation_aborted`. Gibt es keine Sitzung mehr, ist sie fertig. Sonst wartet sie auf `sessions_ended_`, einen Timer als Signal wie beim Client (@kap-client-timer). Das Warten endet, wenn der Completion Handler der letzten Sitzung den Timer abbricht oder wenn jemand die Operation abbricht.

Das Ende der letzten Sitzung kann die Coroutine nicht verpassen. Der Completion Handler einer Sitzung trägt sie unter dem Mutex aus und bestimmt dabei, ob sie die letzte nach dem Stopp war. Nur dann stellt er `sessions_ended_.cancel()` mit `dispatch` in den Strand des Servers. Die Coroutine prüft `all_sessions_ended()` und beginnt im selben Schritt auf diesem Strand zu warten. Läuft `cancel()` vorher, findet die Prüfung die Tabelle schon leer; läuft es nachher, weckt es das Warten; dazwischen kann es nicht laufen. Eine Sitzung, die endet, bevor `stopped_` gesetzt ist, weckt niemanden; sie ist dann aber schon ausgetragen, wenn die Coroutine zum ersten Mal prüft. Laufen mehrere `async_stop`, warten alle auf denselben Timer, und ein `cancel()` weckt sie alle.

#figure(
  sequenz(
    (([Nutzer], farbe.nutzer), ([`server_impl`, Strand], farbe.server), ([Sitzung A], farbe.sitzung), ([Sitzung B], farbe.sitzung)),
    (
      (0, 1, [`async_stop()`: `co_spawn`]),
      (1, 1, [Acceptor zu, `stopped_`], farbe.server),
      (1, 2, [`drain()`]),
      (1, 3, [`drain()`]),
      (1, 1, [wartet auf das Signal], farbe.server),
      (3, 3, [nichts in Bearbeitung: schließt], farbe.sitzung),
      (3, 1, [endet, wird ausgetragen]),
      (2, 2, [neuer Aufruf: `shutting_down`], farbe.sitzung),
      (2, 2, [letzte Antwort geschrieben], farbe.sitzung),
      (2, 2, [schließt], farbe.sitzung),
      (2, 1, [endet als letzte: `cancel()`]),
      (1, 1, [aufgewacht: keine Sitzung mehr], farbe.server),
      (1, 0, [fertig]),
    ),
    breite: 3.9,
  ),
  caption: [Ein geordneter Stopp mit zwei Verbindungen. B hat nichts zu tun und schließt sofort. A lehnt einen neuen Aufruf ab, beantwortet den letzten laufenden und schließt dann. Ihr Completion Handler weckt die Coroutine von `async_stop`.],
) <abb-async-stop>

Was ein Client davon merkt, prüfen die Tests: Ein Aufruf, der schon lief, bekommt seine Antwort, und erst danach schließt die Verbindung („stopping a server gracefully lets the calls in flight finish“). Ein Aufruf, der danach kommt, scheitert mit `shutting_down`; das ist `retryable` und `not_executed`, ein Client mit `max_attempts` sendet ihn also erneut, auch wenn die Prozedur nicht idempotent ist, etwa an einen neuen Server, nachdem er sich neu verbunden hat („calls that arrive while a server stops are refused“). Ein neuer Verbindungsversuch scheitert, denn der Acceptor ist zu.

#erklaeren[`async_stop` schließt den Acceptor und lässt jede Verbindung auslaufen: Sie lehnt neue Aufrufe mit `shutting_down` ab, beantwortet die laufenden und schließt dann. Die Coroutine wartet auf einen Timer, den der Completion Handler der letzten Sitzung abbricht. Weil Prüfen und Warten im selben Schritt auf dem Strand des Servers geschehen und das Wecken dorthin gestellt wird, verpasst sie nichts. Ein Abbruch der Operation schließt die übrigen Verbindungen sofort, wie `stop()`.]

#entscheidung(
  [Auslaufen lassen, mit dem Abbruch als Notausgang],
  lage: [`stop()` schließt alle Verbindungen sofort. Aufrufe, die gerade bearbeitet werden, scheitern auf der Gegenseite, auch wenn ihr Handler fast fertig war, und dürfen nur erneut gesendet werden, wenn die Prozedur idempotent ist. Ein geordnetes Ende darf aber auch nicht ewig auf eine Gegenseite warten, die ihre Antworten nicht liest.],
  optionen: [(a) Nur `stop()`. (b) Auslaufen lassen mit einer festen Frist, die der Server vorgibt. (c) Auslaufen lassen und den Aufrufer entscheiden lassen, wie lange er wartet: Er bricht die Operation ab, etwa mit einem Timer, und dann schließt sie die übrigen Verbindungen wie `stop()`.],
  wahl: [(c). Wie lange ein Stopp dauern darf, weiß die Anwendung, nicht die Bibliothek, und Asio hat für „nicht länger warten“ schon einen Mechanismus, den Abbruch. Abgelehnte Aufrufe tragen `shutting_down`, das ein Client gefahrlos erneut senden darf. Das Auslaufen selbst benutzt die Teile des Gegendrucks: ablehnen, als gäbe es keinen Platz, auf einen Timer als Signal warten und mit `close_when_written` schließen, damit die Ablehnungen noch ankommen (Commit 7d1876a).],
  beleg: [#ort("src/server.cpp", "    static boost::asio::awaitable<void> stop_gracefully(std::shared_ptr<server_impl> self) {"). Tests: „stopping a server gracefully lets the calls in flight finish“, „calls that arrive while a server stops are refused“, „cancelling a graceful stop closes the connections right away“, „servers without connections stop gracefully right away“.],
)

#fragen(
  [Warum braucht der Server einen Mutex, und welche Stellen berühren `sessions_`?],
  [Was ändert sich dadurch, dass die Handler-Tabelle `unique_function` statt `std::function` speichert, und wann legt `unique_function` Speicher an?],
  [Warum wandelt `make_handler` die Argumente sofort um und nicht erst in der Coroutine, und wie entscheidet `call_handler`, ob ein Handler den Kontext bekommt?],
  [Warum ist der reservierte Präfix „remote.“ ein Constraint und kein `static_assert`, und wozu gibt es ihn?],
  [Wie kommt `remote.procedures` in die Handler-Tabelle, und warum braucht die Sitzung dafür keinen Sonderfall?],
  [Welchen Wettlauf schließt die Prüfung von `stopped_` in `add_session`, und warum hält der Completion Handler von `run` die Sitzung?],
  [Wie läuft ein Handler, der mit einem Executor registriert ist, und warum bekommt er den Cancellation Slot des Aufrufs nicht?],
  [Wie läuft `async_stop` ab, und warum kann es das Ende der letzten Sitzung nicht verpassen?],
)
