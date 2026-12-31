#import "../../vorlage.typ": *

= C++-Techniken <kap-techniken>

`remote` ist klein, nutzt aber viele Techniken von modernem C++. Dieses Kapitel sammelt sie zum Nachschlagen: was die Technik ist, wo sie im Code steht und warum sie dort gebraucht wird. Die Abläufe, in denen sie arbeiten, erklären die übrigen Kapitel; hier geht es um das Werkzeug selbst. Die Tabelle am Ende fasst alles auf einer Seite zusammen.

== Prozeduren im Typsystem

=== Partielle Spezialisierung auf einen Funktionstyp

#auszug("include/remote/procedure.h", "template<fixed_string Name, typename Signature, typename... Properties>", zeilen: 2)
#auszug("include/remote/procedure.h", "template<fixed_string Name, typename Result, typename... Args, typename... Properties>", zeilen: 2)

Das primäre Template wird nur deklariert, nie definiert. Die Spezialisierung passt auf jeden Funktionstyp an zweiter Stelle und zerlegt ihn dabei in Ergebnis und Parameterpack: `procedure<"add", int(int, int)>` ergibt `Result = int` und `Args = int, int`. `std::function` arbeitet mit demselben Trick. Wer etwas anderes als einen Funktionstyp einsetzt, etwa `procedure<"x", int>`, bekommt einen Fehler, weil das primäre Template keine Definition hat.

Die Spezialisierung hat zwei Packs, `Args` und `Properties`. Ein primäres Template darf nur ein Pack haben, und nur am Ende. In einer partiellen Spezialisierung sind mehrere erlaubt, solange der Compiler jedes ableiten kann: `Args` aus dem Funktionstyp, `Properties` aus dem Rest der Argumente.

=== Zeichenketten als Template-Argumente: `fixed_string`

#auszug("include/remote/procedure.h", "struct fixed_string {", davor: 1, bis: "    char value[N]{};")

Seit C++20 darf ein Template-Parameter einen Klassentyp haben, wenn der Typ _strukturell_ ist: Alle Basisklassen und Datenmember sind öffentlich, nicht `mutable` und selbst strukturell. Zwei Argumente gelten als gleich, wenn ihre Member gleich sind. `fixed_string` erfüllt das mit einem öffentlichen Array; der Kommentar im Code nennt den Grund, warum `value` nicht privat sein kann. Ein String-Literal wird über den impliziten `consteval`-Konstruktor zum Template-Argument, und die Länge `N` leitet der Compiler aus dem Literal ab, wie bei jeder Ableitung der Argumente eines Klassen-Templates. Weil `N` die abschließende Null mitzählt, schneidet `view()` sie ab.

Damit ist der Name Teil des Typs. Zwei Prozeduren mit verschiedenen Namen haben verschiedene Typen, und `name()` liefert einen `string_view` auf das Template-Argument, ein Objekt mit statischer Lebensdauer. Bis 0.3.0 nahm ein `consteval`-Konstruktor den Namen als `string_view`, und nur die Regel, dass ein konstanter Ausdruck nicht auf ein Objekt mit automatischer Lebensdauer zeigen darf, verhinderte einen hängenden Verweis. Jetzt gibt es gar keinen Konstruktor mehr, der etwas falsch machen könnte (E2 in @kap-entscheidungen).

=== Eigenschaften als Typen: `remote::idempotent`

`remote::idempotent` ist eine leere Struktur, deren einziger Inhalt ihr Name ist. Steht sie hinter der Signatur, ist das Pack `Properties` nicht leer:

#auszug("include/remote/procedure.h", "    constexpr std::string_view name() const noexcept { return Name.view(); }", zeilen: 4)

Ein `static_assert` in der Klasse lässt höchstens eine Eigenschaft zu, und nur diese. Eine Eigenschaft als Typ statt als Konstruktorargument kostet zur Laufzeit nichts, und der Compiler kennt sie überall, wo er den Typ der Prozedur kennt. Beim Binden der Argumente wandert sie als `bool` in die `invocation`, denn erst der Client entscheidet, ob er einen Aufruf erneut sendet (@kap-client-wiederholen).

=== `inline constexpr`

Prozeduren werden als `inline constexpr` in Headern deklariert. `constexpr` macht sie zu Konstanten, die der Compiler zur Übersetzungszeit anlegt. `inline` sorgt dafür, dass es über alle Übersetzungseinheiten genau ein Objekt gibt und die One-Definition-Rule nicht verletzt wird. Seit 0.4.0 braucht die Deklaration kein Konstruktorargument mehr: `inline constexpr remote::procedure<"add", int(int, int)> add;` legt ein leeres Objekt an, dessen ganzer Inhalt im Typ steht.

=== Faltausdrücke und `sizeof...`

#auszug("include/remote/procedure.h", "    invocation<Result> operator()(const Args &... args) const {", zeilen: 7)

`sizeof...(Args)` ist die Zahl der Elemente im Pack, zur Übersetzungszeit. `(packer.pack(args), ...)` ist ein unärer Faltausdruck über den Komma-Operator: Er wird zu `packer.pack(a1), packer.pack(a2), …`. Der Komma-Operator legt die Reihenfolge der Auswertung fest, von links nach rechts.

Faltausdrücke stehen auch in Bedingungen und `static_assert`s. `(detail::narrowing<Ts, Args> || ...)` entfaltet zwei Packs gleicher Länge paarweise, im nächsten Abschnitt mehr dazu.

=== Member mit Referenz-Qualifizierer

#auszug("include/remote/procedure.h", "    const msgpack::sbuffer &params() const & noexcept { return params_; }", zeilen: 4)
#auszug("include/remote/procedure.h", "    invocation with_timeout(std::chrono::milliseconds timeout) && {", zeilen: 4)

Das `&&` hinter der Parameterliste heißt: Diese Methode gibt es nur für R-Werte, also temporäre oder mit `std::move` verschobene Objekte. `add(1, 2).with_timeout(1s)` übersetzt, `auto i = add(1, 2); i.with_timeout(1s);` nicht. Weil die Methode nur auf Objekten aufgerufen wird, die danach niemand mehr braucht, darf sie `*this` verschieben, statt die Bytes zu kopieren.

`params()` gibt es zweimal: Die Überladung mit `const &` liefert eine Referenz auf die Bytes, die mit `&&` nimmt sie heraus. `client::async_call` ruft `std::move(call).params()` auf und reicht die serialisierten Argumente so ohne Kopie an die Anfrage weiter, die sie als Nutzlast hinter ihren Kopf hängt (@kap-verbindung-senden).

=== Namen zur Übersetzungszeit prüfen: `service`

#auszug("include/remote/procedure.h", "template<auto... Procedures>", zeilen: 4)
#auszug("include/remote/procedure.h", "consteval bool unique_names(std::initializer_list<std::string_view> names) {", zeilen: 8)

`template<auto... Procedures>` nimmt Objekte als Template-Argumente, hier die Prozeduren selbst. Das geht, weil ein `procedure` eine leere Klasse und damit strukturell ist. Die Bedingung ruft eine `consteval`-Funktion auf, die doppelte Namen sucht. Eine Bedingung muss ohnehin ein konstanter Ausdruck sein; `consteval` stellt zusätzlich sicher, dass `unique_names` nie zur Laufzeit läuft. `remote::service<kv::put, kv::get, kv::put>` übersetzt nicht.

== Concepts und Bedingungen

=== Concepts statt Typmerkmale

#auszug("include/remote/procedure.h", "concept msgpack_serializable =", davor: 1, zeilen: 4)

Ein Concept ist ein benanntes Prädikat über Typen. `msgpack_serializable` verknüpft Typmerkmale mit `&&` und `||`, und `detail::has_msgpack_members` ist ein requires-Ausdruck: Er prüft, ob sich `cvalue.msgpack_pack(packer)` und `value.msgpack_unpack(obj)` bilden lassen. Was der Compiler nicht bilden kann, macht den requires-Ausdruck falsch, statt einen Fehler auszulösen.

Der Kommentar über dem Concept nennt seine Grenze. msgpack fällt für Typen ohne Adaptor auf die Member `msgpack_pack` und `msgpack_unpack` zurück, die `MSGPACK_DEFINE` deklariert, und scheitert erst in deren Rumpf. Ein Concept sieht nur Deklarationen und kann deshalb nicht jeden Typ erkennen, den msgpack ablehnt. Es fängt den häufigen Fehler: Zeiger und Aggregate ohne `MSGPACK_DEFINE`. Für ein Aggregat mit eigenem Adaptor gibt es den Ausweg, `is_msgpack_adapted` zu spezialisieren. Darauf bauen `owning_value`, das zusätzlich Sichten wie `std::string_view` als Ergebnis ablehnt, weil sie auf die freigegebene Antwort zeigen würden, und `procedure_result`.

=== Verengung erkennen

#auszug("include/remote/procedure.h", "concept narrowing =", davor: 3, zeilen: 4)

Listeninitialisierung verbietet verengende Umwandlungen: `int{1.5}` übersetzt nicht, `int(1.5)` schon. Der requires-Ausdruck nutzt das. Er legt ein Array aus einem Element an, `To[]{from}`, und die Elemente eines Arrays werden aus ihren Initialisierern kopierinitialisiert, mit dem Verbot der Verengung. So prüft der Ausdruck genau „umwandelbar ohne Verengung“, auch für Klassentypen, ohne Konstruktoren mit `std::initializer_list` zu bevorzugen. Denselben Trick schreibt der Standard seit C++20 für den umwandelnden Konstruktor von `std::variant` vor (P0608). `std::type_identity_t` braucht es nur der Syntax wegen: `To[]{…}` ist kein gültiger Ausdruck, ein Alias für den Array-Typ schon.

Erkannt ist die Verengung damit, abgelehnt noch nicht. Das übernimmt eine zweite, gelöschte Überladung von `operator()`:

#auszug("include/remote/procedure.h", "    template<typename... Ts>", davor: 2, zeilen: 3)

Für `add(1.5, 2)` passt das Template genau, denn eine Weiterleitungsreferenz bindet ohne Umwandlung. Die gewöhnliche Überladung bräuchte die Umwandlung `double` → `int`. Die genaue Passung gewinnt, und weil das Template gelöscht ist, übersetzt der Aufruf nicht. Ohne Verengung ist die Bedingung falsch, das Template fällt aus der Auswahl, und die gewöhnliche Überladung bleibt. `add(short{1}, 'x')` übersetzt also weiter, denn Ganzzahl-Promotionen verengen nicht; `add(1, 2LL)` nicht, denn `long long` → `int` verengt.

Die Bedingung prüft zuerst die Längen der Packs. Eine Konjunktion in einer Bedingung wertet ihr zweites Glied nicht aus, wenn das erste falsch ist, und erst bei gleicher Länge darf der Faltausdruck `Ts` und `Args` paarweise entfalten.

=== Bedingung oder `static_assert`

`remote` benutzt beides, mit Absicht. In der Klasse `procedure` prüfen `static_assert`s Ergebnis, Argumente und Eigenschaften. Der Kommentar dort begründet es: In einem Klassen-Template gibt ein `static_assert` mit einem Concept die klarste Meldung, weil der Compiler den Typ und die verletzte Anforderung nennt. `add_procedure` dagegen trägt Bedingungen:

#auszug("include/remote/server.h", "        requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))", davor: 1, zeilen: 2)

Eine Bedingung nimmt die Überladung aus der Auswahl, statt einen Fehler auszulösen. Das macht sie prüfbar. Ein requires-Ausdruck wird für einen Aufruf, der nicht übersetzt, einfach falsch, und ein `static_assert` im Test prüft genau das:

#auszug("tests/test_procedure.cpp", "concept registrable = requires(remote::server &server, const Procedure &proc, Handler handler) {", davor: 1, zeilen: 3)
#auszug("tests/test_procedure.cpp", "static_assert(!registrable<decltype(reserved), void (*)()>);")

Ein `static_assert` im Rumpf von `add_procedure` wäre ein harter Fehler, den kein Test abfangen kann. Deshalb ist der reservierte Präfix „remote.“ als Bedingung gebaut. `test_procedure.cpp` besteht zum größten Teil aus solchen Prüfungen zur Übersetzungszeit (@kap-werkzeuge-tests).

=== Reihenfolge in Bedingungen

Weil eine Konjunktion von links nach rechts geprüft wird und früh abbricht, kann die Reihenfolge ihrer Glieder entscheiden, ob überhaupt übersetzt wird:

#auszug("include/remote/detail/any_stream.h", "    // The first constraint excludes any_stream itself", zeilen: 5)

Ohne das erste Glied würde der Compiler beim Verschieben eines `any_stream` prüfen, ob `any_stream` selbst `async_stream` erfüllt. Dazu gehört `std::move_constructible<any_stream>`, und das zieht genau diesen Konstruktor wieder in Betracht: eine Rekursion. Ähnlich prüft `owning_value` zuerst, ob ein Typ ein Stream ist. Erst danach fragt es, ob er serialisierbar ist, denn diese Frage würde `stream<T>` instanziieren und mit ihm dessen `static_assert` auf den Typ der Elemente.

=== `if constexpr` mit requires-Ausdruck

#auszug("include/remote/transport.h", "void close_stream(Stream &stream) noexcept {", davor: 1)

`close_stream` wählt zur Übersetzungszeit, wie ein Strom geschlossen wird. Ein Socket hat `close`, und wenn er `shutdown` hat, schickt er damit sofort sein FIN. Ein requires-Ausdruck kann direkt in der Bedingung von `if constexpr` stehen. Eine TLS-Verbindung hat kein `close`, aber `lowest_layer()`, und die Rekursion landet beim Socket darunter. Die Concepts `has_close`, `has_lowest_layer` und `has_next_layer` gehören auch zum öffentlichen Concept `async_stream` (@kap-verbindung-strom).

=== Eigene Typmerkmale per Spezialisierung

#auszug("include/remote/detail/handler.h", "struct is_awaitable : std::false_type {};", davor: 1, zeilen: 14)

Das klassische Muster: Das primäre Template sagt `false` oder liefert den Typ unverändert, eine partielle Spezialisierung erkennt den besonderen Fall. Nach demselben Muster erkennen `is_stream` und `stream_value` Streams, `is_view` Sichten, `is_std_array` Arrays fester Länge, `is_procedure` Prozeduren. `serves_result` hat zwei Spezialisierungen: Eine Stream-Prozedur ist nur mit einem `generator` bedienbar, dessen Elemente in die des Streams umwandelbar sind.

Seit C++20 braucht ein Alias auf einen abhängigen Typ kein `typename` mehr (P0634), etwa `using call_signature = call_signature_of<Result>::type;` in `call.h`. Als Template-Argument, wie in `callable_for`, bleibt es nötig.

=== `if constexpr`

In `invoke` wählt `if constexpr` zur Übersetzungszeit einen von vier Zweigen: Ergebnis `void` oder nicht, Handler synchron oder asynchron (@kap-server-typloeschung). Der verworfene Zweig wird nicht instanziiert. Deshalb steht `co_await call_handler(…)` im selben Funktionsrumpf wie der Aufruf eines synchronen Handlers, ohne dass `co_await` auf einem `int` je übersetzt werden müsste. Ebenso entscheidet `call_handler`, ob ein Handler den Kontext bekommt:

#auszug("include/remote/detail/handler.h", "decltype(auto) call_handler(Handler &handler, [[maybe_unused]] context &ctx, std::tuple<Values...> &&arguments) {", davor: 3, zeilen: 11)

`[[maybe_unused]]` ist nötig, weil `ctx` im ersten Zweig nicht vorkommt. Ein Handler ohne Kontext zahlt nichts dafür, dass es den Kontext gibt.

== Typlöschung

Typlöschung versteckt einen konkreten Typ hinter einer einheitlichen Schnittstelle, damit Code ohne Template mit beliebigen Typen arbeiten kann. `remote` nutzt drei Formen:

- *Eine eigene Tabelle von Funktionen:* `unique_function` nimmt Handler jedes Typs auf, die Handler-Tabelle speichert sie.
- *Eine virtuelle Basisklasse:* `any_stream` nimmt Ströme jedes Typs auf, bis auf TCP-Sockets, die es direkt hält.
- *Typen aus Asio und der Standardbibliothek:* `any_io_executor` für Executoren, `any_completion_handler` für Completion Handler, `std::exception_ptr` für Ausnahmen.

Der Preis ist ein indirekter Aufruf und für große Objekte eine Speicheranforderung.

=== `unique_function`: Funktionen, die nur verschoben werden

`std::function` verlangt kopierbare Funktionsobjekte. Bis 0.3.0 legte `add_procedure` deshalb jeden Handler in einen `std::shared_ptr`. C++23 bringt `std::move_only_function`, aber eine C++20-Bibliothek kann sie nicht benutzen. `detail::unique_function` füllt die Lücke:

#auszug("include/remote/detail/unique_function.h", "    static constexpr bool stored_inline =", davor: 1, zeilen: 2)
#auszug("include/remote/detail/unique_function.h", "    unique_function(F &&f) {", davor: 3, zeilen: 10)

Ein Funktionsobjekt bis zur Größe von drei Zeigern liegt in einem Puffer im Objekt selbst, ein größeres auf dem Heap, und der Puffer hält dann einen Zeiger darauf. Für den Puffer muss das Objekt ohne Ausnahme verschiebbar sein, weil der Verschiebekonstruktor von `unique_function` `noexcept` ist und das gespeicherte Objekt mitverschiebt. Statt virtueller Funktionen gibt es je gespeichertem Typ eine Tabelle aus drei Funktionszeigern: aufrufen, verschieben, zerstören. So muss das Funktionsobjekt von keiner Basisklasse erben.

#auszug("include/remote/detail/unique_function.h", "    struct inline_functions {", davor: 4, zeilen: 12)

Die Funktionen erreichen das Objekt über `std::launder`. Der Zeiger auf den Puffer zeigt formal auf Bytes, nicht auf das Objekt, das darin konstruiert wurde; `launder` liefert einen Zeiger, über den der Zugriff erlaubt ist.

#vorsicht[Die Tabellen sind konstante Initialisierer, und dort zeigte erst die CI unter Windows zwei Eigenheiten von MSVC. MSVC wandelte Lambdas in diesen Initialisierern nicht in Funktionszeiger um und fand den Destruktor eines Template-Parameters nicht, den ein Lambda nannte. Deshalb sind die Funktionen statische Memberfunktionen von Klassen-Templates, und `std::destroy_at` ruft den Destruktor. Mit benannten Initialisierern gebaut, warnte MSVC außerdem (C4268), die Tabellen würden mit Nullen gefüllt; jetzt hat `vtable` einen `constexpr`-Konstruktor (F24 in @kap-entscheidungen).]

=== `any_stream`: Laufzeit-Polymorphie mit Abkürzung

#auszug("include/remote/detail/any_stream.h", "    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {", zeilen: 13)

Eine Verbindung über beliebige Ströme ließe sich auch als Template bauen. Dann stünde der Code der Verbindung in Headern und würde in jedem Programm für jeden Stromtyp neu übersetzt. Typlöschung hält ihn in der Bibliothek, kostet aber je Lese- und Schreibvorgang einen indirekten Aufruf und einen typgelöschten Completion Handler mit typgelöschtem Executor. Das sind etwa fünf Prozent des Durchsatzes kleiner Aufrufe. TCP, der häufige Fall, zahlt das nicht, denn `any_stream` hält einen `tcp::socket` direkt in einem `std::optional` und fragt bei jedem Vorgang, ob es ihn gibt. Beide Wege laufen durch `start`, das Ausnahmen beim Starten in Fehlercodes verwandelt, auf dem gelöschten Weg zusammen mit dem Modell. Dafür gibt es dem Strom den Handler in einer Hülle, `watched_handler`, und eine Hülle muss weiterreichen, was am Handler hängt: Executor, Allocator, Cancellation Slot und Immediate Executor über eine Spezialisierung von `boost::asio::associator`, den Hinweis auf eine Fortsetzung über `asio_handler_is_continuation` (@kap-verbindung-strom-ausnahmen).

`any_stream` ist selbst ein Ein-/Ausgabe-Objekt im Sinne von Asio: Seine Operationen nehmen jedes Completion Token, weil `async_initiate` eine Initiierungsfunktion mit dem Token verbindet (@kap-verbindung-strom).

== Asynchrone Operationen

=== Completion Tokens und `async_result`

`client::async_call` gibt `auto` zurück, und was das ist, bestimmt das Token (@kap-grundlagen-tokens). Der Mechanismus dahinter heißt `async_result<Token, Signature>`: Für jedes Token gibt es eine Spezialisierung, die festlegt, wie die Operation gestartet wird und was zurückkommt. `remote` schreibt keine solche Spezialisierung, sondern baut seine Operationen mit Werkzeugen, die das Token weiterreichen:

- `async_compose` für Aufrufe und das nächste Element eines Streams (@kap-client-op),
- `co_spawn` für Verbinden und sanftes Stoppen,
- `async_initiate` für Lesen und Schreiben über `any_stream` und die Pipe.

Die Voreinstellung `default_completion_token_t<executor_type>` ist bei `any_io_executor` `deferred`. Die Kommentare `NOLINT(cppcoreguidelines-missing-std-forward)` an diesen Stellen haben einen gemeinsamen Grund: `async_compose` und `async_initiate` nehmen das Token als L-Wert-Referenz und reichen es selbst weiter.

=== Zugeordnete Eigenschaften

Ein Completion Handler bringt mehr mit als seine Funktion: einen zugeordneten Executor, einen zugeordneten Allocator und einen Cancellation Slot (@kap-grundlagen-compose). Asio findet sie über Assoziatoren, also über Member wie `get_executor()` und `get_allocator()` oder über Hüllen wie `bind_executor`. Die Operation eines Aufrufs beachtet alle drei (@kap-client-strandop):

#auszug("include/remote/detail/strand_op.h", "state_ptr<State> make_state(const Allocator &allocator, const Executor &executor, Args &&...args) {", davor: 1, zeilen: 8)

Hat der Handler keinen eigenen Allocator, ist sein zugeordneter `std::allocator<void>`. Dann nimmt `make_state` den wiederverwendenden Allocator von Asio, wie Asio es für seine eigenen Operationen tut. `remote` ordnet auch selbst zu: Der Handler eines Schritts auf dem Strand erklärt den Strand zu seinem Executor und den Allocator des Aufrufers zu seinem, damit Asio die Operationen, auf die der Schritt wartet, mit diesem Allocator anlegt:

#auszug("include/remote/detail/strand_op.h", "    executor_type get_executor() const noexcept { return state_->strand(); }", davor: 2, zeilen: 5)

Umgekehrt kann man eine Zuordnung gezielt kappen. `invoke_on` bindet einen leeren Cancellation Slot an `use_awaitable`, damit ein Abbruch auf dem Strand nicht einen Handler erreicht, der gerade auf einem anderen Executor läuft (@kap-server-executor).

=== Ein eigener Promise-Typ: `generator`

Eine Funktion ist eine Coroutine, sobald sie `co_yield`, `co_await` oder `co_return` benutzt. Was dann geschieht, legt der `promise_type` ihres Rückgabetyps fest:

#auszug("include/remote/generator.h", "    class promise_type {", bis: "        std::suspend_never await_transform(U &&) = delete;")

- `get_return_object` baut den `generator` aus dem Handle der Coroutine; der Generator besitzt den Frame und zerstört ihn in seinem Destruktor.
- `initial_suspend` hält die Coroutine vor ihrem ersten Schritt an: Der Generator ist träge, sein Rumpf läuft erst, wenn jemand ein Element verlangt.
- `final_suspend` hält sie auch am Ende an, damit der Frame bleibt und `done()` das Ende anzeigen kann.
- `yield_value` kopiert oder verschiebt das Element sofort in ein `std::optional`, damit auch ein temporäres Objekt geliefert werden kann, das am Ende des `co_yield`-Ausdrucks stirbt.
- `unhandled_exception` merkt sich eine Ausnahme, und `next()` wirft sie beim Aufrufer erneut.
- `await_transform` ist gelöscht. Hat ein Promise-Typ dieses Member, wird jedes `co_await` im Rumpf zu seinem Aufruf, und weil es gelöscht ist, übersetzt `co_await` nicht. Ein Generator kann also nicht warten; `co_yield` geht über `yield_value` und bleibt erlaubt.

Die Member sind absichtlich nicht `static`, obwohl einige es sein könnten. Der Compiler ruft sie auf dem Objekt des Promise auf, und clang-tidy würde jede Generator-Coroutine dafür anmerken. Wie die Sitzung die Elemente zieht, beschreibt @kap-streams-generator.

== Werte und Fehler

=== `std::variant` und benannte Initialisierer

Eine Nachricht ist `std::variant<request, response, notification>`. `std::get_if<request>(&msg)` liefert einen Zeiger oder `nullptr`, eine billige Typprüfung ohne Ausnahme. Gebaut werden die Strukturen mit benannten Initialisierern aus C++20:

#auszug("src/protocol.cpp", "            return request{.msgid = parse_msgid(fields[1]),", zeilen: 3)

Auch das Ziel eines Aufrufs ist eine Variante: der Client oder die Sitzung eines Peers, nie beides.

#auszug("include/remote/detail/call.h", "using call_target = std::variant<std::shared_ptr<client_impl>, std::weak_ptr<session>>;", davor: 2, zeilen: 1)
#auszug("src/call.cpp", "std::shared_ptr<session> session_of(const call_target &target) {", zeilen: 6)

Vorher waren es zwei Member, von denen jeder Aufruf einen leer ließ, und Clang 23 warnte vor den benannten Initialisierern, die einen davon ausließen. Die Variante drückt das Entweder-oder im Typ aus, und die Warnung verschwand mit dem Grund für sie.

=== Heterogene Suche

#auszug("include/remote/detail/handler.h", "struct transparent_string_hash {", zeilen: 7)
#auszug("include/remote/detail/handler.h", "using handler_table =", zeilen: 1)

Eine `std::unordered_map<std::string, V>` sucht normalerweise nur mit `std::string`. Hat sie einen Hash mit `is_transparent` und als Vergleich `std::equal_to<>`, nimmt `find` seit C++20 jeden Typ, den Hash und Vergleich verstehen, hier `std::string_view`. So sucht die Sitzung mit dem Namen direkt aus der Nachricht, ohne einen `std::string` zu bauen, auf dem Client wie auf dem Server.

=== `error_category`, ADL und Fehlerbedingungen

`remote::error` wird über eine eigene `error_category`, ein `make_error_code` im selben Namensraum und die Spezialisierung `is_error_code_enum` zu einem Fehlercode (@kap-fehler). `make_error_code` wird über argumentabhängige Suche (ADL) gefunden: Weil das Argument vom Typ `remote::error` ist, sucht der Compiler die Funktion auch im Namensraum `remote`. Die Kategorie ist ein funktionslokales `static`, das C++ seit C++11 threadsicher initialisiert.

`remote::condition` funktioniert genauso, nur als Fehlerbedingung: `make_error_condition` und `is_error_condition_enum`. Ein Vergleich `ec == remote::condition::retryable` fragt beide Kategorien. Die Kategorie der Bedingung entscheidet in `equivalent` für Codes _jeder_ Kategorie, auch für die von Asio und vom Betriebssystem (#ort("src/error.cpp", "bool equivalent(const boost::system::error_code &code, int value) const noexcept override {")). Die Kategorie von `remote::error` ordnet ihre Fehler umgekehrt portablen Bedingungen zu:

#auszug("src/error.cpp", "    boost::system::error_condition default_error_condition(int value) const noexcept override {", zeilen: 15)

Damit gilt `error::timed_out == boost::system::errc::timed_out`, und Code, der nur die portablen Bedingungen kennt, versteht die Fehler von `remote` (@kap-fehler-bedingungen).

=== `std::formatter` spezialisieren

#auszug("include/remote/error.h", "struct std::formatter<remote::error> : std::formatter<std::string_view> {", davor: 1, zeilen: 6)

Eine Spezialisierung von `std::formatter` für einen eigenen Typ ist im Namensraum `std` erlaubt. Weil sie von `std::formatter<std::string_view>` erbt, übernimmt sie dessen `parse` und versteht damit dieselben Angaben wie ein String, Breite und Ausrichtung eingeschlossen: `std::format("[{:>12}]", remote::error::timed_out)` ergibt `"[   timed out]"`. `format` baut nur die Meldung und gibt sie weiter.

=== Überlauf bei `std::chrono`

#auszug("src/call.cpp", "std::chrono::steady_clock::time_point deadline_after(std::chrono::milliseconds timeout) noexcept {", zeilen: 12)

`deadline_after` (@kap-client-fristen) schützt vor einem Überlauf, der leicht übersehen wird: `steady_clock::now() + milliseconds::max()` rechnet in Nanosekunden und läuft über. Die Funktion vergleicht deshalb in Millisekunden mit dem Abstand bis `time_point::max()`, mit `duration_cast` in die gröbere Einheit, die nicht überlaufen kann. Dasselbe Muster schützt das Verdoppeln der Wartezeit vor einem erneuten Versuch: `retry_policy::wait_after` vergleicht `wait > max_delay / 2`, bevor es verdoppelt (@kap-client-wiederholen).

== Besitz und Lebensdauer

=== RAII für beliebige Aufräumarbeit

#auszug("src/session.cpp", "    const boost::scope::scope_exit unregister{[&] { self->end_incoming(*call); }};", davor: 1, zeilen: 1)

`boost::scope::scope_exit` führt eine Funktion aus, wenn es seinen Gültigkeitsbereich verlässt, auf jedem Weg: normales Ende, Ausnahme, Zerstörung des Coroutinen-Frames. `serve_request` trägt damit den eingehenden Aufruf aus, sobald seine Antwort unterwegs ist (@kap-sitzung-eingehend). Es ist dasselbe Prinzip wie `std::lock_guard`, nur für beliebigen Code.

=== `enable_shared_from_this`

`client_impl`, `server_impl`, `session`, `connection` und `pipe_state` erben von `std::enable_shared_from_this`. Damit kann ein Objekt, das ein `shared_ptr` verwaltet, in einer Methode einen weiteren `shared_ptr` auf sich selbst erzeugen, etwa um ihn einer Coroutine mitzugeben: Die Sitzung startet `serve_request(shared_from_this(), …)`, der Server `accept(shared_from_this())`. `shared_from_this()` auf einem Objekt, das kein `shared_ptr` verwaltet, wirft `std::bad_weak_ptr`. Deshalb entstehen diese Objekte immer mit `std::make_shared`.

=== `weak_ptr` für Rückverweise

Ein `peer` verweist auf seine Sitzung mit einem `std::weak_ptr`:

#auszug("include/remote/peer.h", "    friend bool operator==(const peer &a, const peer &b) noexcept {", davor: 1, zeilen: 3)

Ein gehaltener Peer hält die Verbindung nicht am Leben, und es entstehen keine Zyklen aus `shared_ptr`. Ein Handler, der Peers seiner Abonnenten sammelt, würde sonst jede Sitzung für immer festhalten. Wer die Sitzung braucht, holt sie mit `lock()`, wie `session_of` im vorletzten Abschnitt: Ist sie beendet, kommt `nullptr` zurück, und der Aufruf scheitert mit `not_connected` (@kap-peer-lebensdauer). Der Vergleich benutzt `owner_before` und vergleicht damit die Kontrollblöcke, ohne zu sperren. Zwei Peers sind gleich, wenn sie dieselbe Sitzung meinen, auch wenn es diese nicht mehr gibt.

=== `thread_local` statt Lock

#auszug("src/retry.cpp", "std::minstd_rand &generator() noexcept {", davor: 3, zeilen: 6)

Die Wartezeiten vor einem erneuten Versuch brauchen Zufall, aber keinen guten: Sie müssen sich nur zwischen Clients unterscheiden, die zur selben Zeit gescheitert sind. Jeder Thread hat seinen eigenen Generator, also braucht es keinen Lock. Er ist aus der Uhr und der Thread-ID gesät, was anders als `std::random_device` nicht scheitern kann.

=== Eine Funktion als C-Callback

msgpack nimmt eine Referenzfunktion als Funktionszeiger `bool (*)(type, size_t, void *)`. `reference_large_payloads` (#ort("src/connection.cpp", "bool reference_large_payloads(")) ist eine freie Funktion ohne Zustand in einem anonymen Namensraum. Sie hat genau diese Signatur und lässt sich deshalb als Zeiger übergeben; ein Lambda ohne Captures ginge ebenso. Die Schwelle steht als Konstante im Code, der `void *` für Nutzerdaten bleibt `nullptr` (@kap-verbindung-referenzen).

== Übersicht

// The table is about a page long: let it break, here only.
#show figure.where(kind: table): set block(breakable: true)

#figure(
  table(
    columns: (1.3fr, auto, 1.5fr),
    table.header[Technik][Wo][Wozu],
    [Partielle Spezialisierung auf `R(Args...)`], [`procedure.h`], [Signatur in Ergebnis und Pack zerlegen],
    [Klassentyp als Template-Argument], [`fixed_string`], [Name im Typ, kann nicht hängen],
    [Eigenschaften als Typen], [`remote::idempotent`], [Wiederholbarkeit ohne Laufzeitkosten],
    [`inline constexpr`], [`kv_api.h`, Tests], [ein Objekt über alle Übersetzungseinheiten],
    [Faltausdruck, `sizeof...`], [`procedure.h`], [Pack serialisieren; Packs paarweise prüfen],
    [Ref-Qualifizierer `&` und `&&`], [`invocation`], [nur auf temporären Objekten; Bytes ohne Kopie herausnehmen],
    [`template<auto...>`, `consteval` in Bedingungen], [`service`], [doppelte Namen ablehnen],
    [Concepts, requires-Ausdrücke], [`procedure.h`, `handler.h`, `transport.h`], [Typen, Handler und Ströme prüfen],
    [Verengung per Listeninitialisierung, gelöschte Überladung], [`narrowing`, `operator()`], [`add(1.5, 2)` übersetzt nicht],
    [Bedingung statt `static_assert`], [`add_procedure`], [in Tests per Concept prüfbar],
    [Reihenfolge in Bedingungen], [`any_stream`, `owning_value`], [Rekursion und Instanziierung vermeiden],
    [`if constexpr` mit requires-Ausdruck], [`close_stream`], [Schließen je nach Schicht des Stroms],
    [eigene Merkmale per Spezialisierung], [`is_awaitable`, `is_stream`, `is_view`], [asynchrone Handler und Streams erkennen],
    [`if constexpr`], [`invoke`, `call_handler`], [vier Fälle; Kontext ja oder nein],
    [Typlöschung mit eigener Tabelle], [`unique_function`], [Handler, die nur verschoben werden können],
    [Typlöschung mit virtueller Basis], [`any_stream`], [beliebige Ströme, TCP ohne Umweg],
    [Completion Tokens, `async_result`], [`client.h`, `call.h`], [eine API für `co_await`, Future und Callback],
    [zugeordnete Eigenschaften], [`strand_op.h`], [Executor, Allocator und Abbruch des Aufrufers],
    [eigener `promise_type`], [`generator`], [Streams mit `co_yield`],
    [`std::variant`, `get_if`], [`protocol.h`, `call.h`], [Nachrichten; Ziel eines Aufrufs],
    [benannte Initialisierer], [`protocol.cpp`, `client.h`], [lesbare Initialisierung von Strukturen],
    [heterogene Suche], [`handler.h`], [Suche mit `string_view` ohne Kopie],
    [`error_category`, ADL, Fehlerbedingungen], [`error.h`, `error.cpp`], [`ec == remote::condition::retryable`],
    [`std::formatter`], [`error.h`], [Fehler mit `std::format` ausgeben],
    [Überlaufschutz bei `chrono`], [`deadline_after`, `wait_after`], [große Fristen bedeuten „nie“],
    [`scope_exit`], [`session.cpp`], [Austragen auf jedem Weg],
    [`enable_shared_from_this`], [Implementierungen, `session`], [Selbstbesitz in Coroutinen],
    [`weak_ptr`, `owner_before`], [`peer`], [Rückverweis ohne Besitz],
    [`thread_local`], [`retry.cpp`], [Zufall ohne Lock],
    [Funktion als C-Callback], [`connection.cpp`], [Referenzfunktion für msgpack],
    [statische Coroutinen mit `self`], [`client_impl`, `session`, `server_impl`], [Besitz im Frame],
  ),
  caption: [C++-Techniken in `remote`.],
)

#fragen(
  [Wie wird der Name einer Prozedur Teil ihres Typs, und was muss ein Typ erfüllen, damit er Template-Argument sein kann?],
  [Wie erkennt `narrowing` eine verengende Umwandlung, und warum macht eine gelöschte Überladung `add(1.5, 2)` unübersetzbar?],
  [Warum prüft `procedure` seine Typen mit `static_assert`, `add_procedure` den Handler aber mit einer Bedingung?],
  [Wie speichert `unique_function` einen Handler ohne Speicheranforderung, und warum muss der Handler dafür ohne Ausnahme verschiebbar sein?],
  [Was spricht bei `any_stream` für Typlöschung und gegen ein Template, und warum ist TCP davon ausgenommen?],
  [Welche zugeordneten Eigenschaften eines Completion Handlers beachtet ein Aufruf, und wie ordnet `remote` selbst etwas zu?],
  [Was legt der `promise_type` von `generator` fest, und wie verbietet er `co_await`?],
  [Wie wird `error::timed_out` gleich `errc::timed_out`, und wer entscheidet, ob ein Fehler von Asio `retryable` ist?],
)
