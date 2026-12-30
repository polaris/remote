#import "../../vorlage.typ": *

= C++-Techniken <kap-techniken>

`remote` ist klein, nutzt aber viele Techniken von modernem C++. Dieses Kapitel sammelt sie zum Nachschlagen: was die Technik ist, wo sie im Code steht und warum sie dort gebraucht wird. Die Tabelle am Ende fasst alles auf einer Seite zusammen.

== Partielle Spezialisierung auf einen Funktionstyp

#auszug("include/remote/procedure.h", "template<typename Signature>", zeilen: 2)
#auszug("include/remote/procedure.h", "template<typename Result, typename... Args>", zeilen: 2)

Das primäre Template wird nur deklariert, nie definiert. Die Spezialisierung `procedure<Result(Args...)>` passt auf jeden Funktionstyp und zerlegt ihn dabei in Ergebnis und Parameterpack. `procedure<int(int, int)>` ergibt also `Result = int`, `Args = int, int`. `std::function` arbeitet mit demselben Trick. Wer etwas anderes als einen Funktionstyp einsetzt, etwa `procedure<int>`, bekommt einen Fehler, weil das primäre Template keine Definition hat.

== `inline constexpr` und `consteval`

Prozeduren werden als `inline constexpr` in Headern deklariert. `constexpr` macht sie zu Konstanten, die der Compiler zur Übersetzungszeit anlegt. `inline` sorgt dafür, dass es über alle Übersetzungseinheiten genau ein Objekt gibt und die One-Definition-Rule nicht verletzt wird.

Der Konstruktor ist `consteval`:

#auszug("include/remote/procedure.h", "    consteval explicit procedure(std::string_view name) noexcept", zeilen: 3)

Eine `consteval`-Funktion muss zur Übersetzungszeit ausgewertet werden. Das Ergebnis eines konstanten Ausdrucks darf keinen Zeiger auf ein Objekt mit automatischer Lebensdauer enthalten. Damit kann ein `procedure` nur Namen mit statischer Lebensdauer tragen, praktisch String-Literale. `procedure<int()> p{std::string{"x"}}` übersetzt nicht, und der `string_view` im Objekt kann nie ins Leere zeigen. Bis Version 0.2.0 war der Konstruktor `constexpr`, und ein Name aus einem temporären `std::string` übersetzte und hing.

== Faltausdrücke und `sizeof...`

```cpp
packer.pack_array(sizeof...(Args));
(packer.pack(args), ...);
```

`sizeof...(Args)` ist die Zahl der Elemente im Pack, zur Übersetzungszeit. `(packer.pack(args), ...)` ist ein unärer Faltausdruck über den Komma-Operator: Er wird zu `packer.pack(a1), packer.pack(a2), …`. Der Komma-Operator legt die Reihenfolge der Auswertung fest, von links nach rechts.

== Member mit Referenz-Qualifizierer

#auszug("include/remote/procedure.h", "    invocation with_timeout(std::chrono::milliseconds timeout) && {", zeilen: 4)

Das `&&` hinter der Parameterliste heißt: Diese Methode gibt es nur für R-Werte, also temporäre oder mit `std::move` verschobene Objekte. `add(1, 2).with_timeout(1s)` übersetzt, `auto i = add(1, 2); i.with_timeout(1s);` nicht. Weil die Methode nur auf Objekten aufgerufen wird, die danach niemand mehr braucht, darf sie `*this` verschieben, statt die Bytes zu kopieren.

== Typmerkmale und `static_assert`

`add_procedure` nutzt die Merkmale der Standardbibliothek, um den Handler zu prüfen, bevor er tief in Templates verschwindet:

- `std::decay_t<T>` entfernt Referenz und `const`: Aus `const std::string &` wird `std::string`.
- `std::is_invocable_v<F, Args...>` prüft, ob sich `F` mit diesen Argumenten aufrufen lässt.
- `std::invoke_result_t<F, Args...>` liefert den Ergebnistyp des Aufrufs.
- `std::is_convertible_v<From, To>` prüft die Umwandelbarkeit.

Dazu kommen zwei eigene Merkmale, gebaut nach dem klassischen Muster „primäres Template `false`, Spezialisierung `true`“:

#auszug("include/remote/server.h", "struct is_awaitable : std::false_type {};", davor: 1, zeilen: 14)

Seit C++20 braucht ein Alias wie `using value = detail::awaitable_value<handler_result>::type;` kein `typename` mehr vor dem abhängigen Namen (P0634); der Kontext macht klar, dass es ein Typ ist.

== `if constexpr`

In `invoke` wählt `if constexpr` zur Übersetzungszeit einen von vier Zweigen (@kap-server-typloeschung). Der verworfene Zweig wird nicht instanziiert. Deshalb steht `co_await std::apply(*handler, …)` im selben Funktionsrumpf wie der Aufruf eines synchronen Handlers, ohne dass `co_await` auf einem `int` je übersetzt werden müsste.

== Typlöschung

`procedure_handler` ist eine `std::function` mit fester Signatur. Hinter ihr verschwindet der konkrete Typ jedes Handlers, und die Tabelle `handlers_` kann alle Handler aufnehmen. Dasselbe Prinzip steckt in `any_io_executor`, der Executoren aller Typen aufnimmt, und in `std::exception_ptr`, der Ausnahmen aller Typen trägt. Der Preis ist ein indirekter Aufruf und bei großen Funktionsobjekten eine Speicheranforderung; bei einer Netzwerkanfrage fällt das nicht ins Gewicht.

`std::function` verlangt kopierbare Funktionsobjekte. `remote` legt den Handler deshalb in einen `std::shared_ptr`. C++23 bietet mit `std::move_only_function` eine Alternative, die keine Kopierbarkeit verlangt (@kap-ausblick).

== Completion Tokens und `async_result`

`client::async_call` gibt `auto` zurück, und was das ist, bestimmt das Token (@kap-grundlagen-tokens). Der Mechanismus dahinter heißt `async_result<Token, Signature>`: Für jedes Token gibt es eine Spezialisierung, die festlegt, wie die Operation gestartet wird und was zurückkommt. `remote` muss diese Spezialisierungen nicht selbst schreiben, weil es jede Operation mit `co_spawn` umsetzt und `co_spawn` das Token weiterreicht. Die Voreinstellung `default_completion_token_t<executor_type>` ist bei `any_io_executor` `deferred`.

== `std::variant` und benannte Initialisierer

Eine Nachricht ist `std::variant<request, response, notification>`. `std::get_if<request>(&msg)` liefert einen Zeiger oder `nullptr`, eine billige Typprüfung ohne Ausnahme. Gebaut werden die Strukturen mit benannten Initialisierern aus C++20:

#auszug("src/protocol.cpp", "            return request{.msgid = parse_msgid(fields[1]),", zeilen: 3)

== Heterogene Suche

#auszug("src/server.cpp", "struct transparent_string_hash {", zeilen: 7)

Eine `std::unordered_map<std::string, V>` sucht normalerweise nur mit `std::string`. Hat sie einen Hash mit `is_transparent` und als Vergleich `std::equal_to<>`, nimmt `find` seit C++20 jeden Typ, den Hash und Vergleich verstehen, hier `std::string_view`. So sucht der Server mit dem Namen direkt aus der Nachricht, ohne einen `std::string` zu bauen.

== `error_category` und ADL

`remote::error` wird über eine eigene `error_category`, ein `make_error_code` im selben Namensraum und die Spezialisierung `is_error_code_enum` zu einem Fehlercode (@kap-fehler). `make_error_code` wird über argumentabhängige Suche gefunden: Weil das Argument vom Typ `remote::error` ist, sucht der Compiler die Funktion auch im Namensraum `remote`. Die Kategorie ist ein funktionslokales `static`, das C++ seit C++11 threadsicher initialisiert.

== Überlauf bei `std::chrono`

`deadline_after` (@kap-client-fristen) schützt vor einem Überlauf, der leicht übersehen wird: `steady_clock::now() + milliseconds::max()` rechnet in Nanosekunden und läuft über. Die Funktion vergleicht deshalb in Millisekunden mit dem Abstand bis `time_point::max()`, mit `duration_cast` in die gröbere Einheit, die nicht überlaufen kann.

== Eine Funktion als C-Callback

msgpack nimmt eine Referenzfunktion als Funktionszeiger `bool (*)(type, size_t, void *)`. `reference_large_payloads` ist eine freie Funktion ohne Zustand in einem anonymen Namensraum. Sie hat genau diese Signatur und lässt sich deshalb als Zeiger übergeben; ein Lambda ohne Captures ginge ebenso. Die Schwelle steht als Konstante im Code, der `void *` für Nutzerdaten bleibt `nullptr`.

== RAII für beliebige Aufräumarbeit

`boost::scope::scope_exit` führt eine Funktion aus, wenn es den Gültigkeitsbereich verlässt, auf jedem Weg: normales Ende, Ausnahme, Zerstörung des Coroutinen-Frames. `transact` trägt damit den wartenden Aufruf aus (@kap-client-transact). Es ist dasselbe Prinzip wie `std::lock_guard`, nur für beliebigen Code.

== `enable_shared_from_this`

`client_impl`, `server_impl` und `connection` erben von `std::enable_shared_from_this`. Damit kann ein Objekt, das von einem `shared_ptr` verwaltet wird, in einer Methode einen weiteren `shared_ptr` auf sich selbst erzeugen, etwa um ihn in einen Callback zu fangen (`dispatch` in `close()`, der Handler in `write_next()`). `shared_from_this()` auf einem Objekt, das nicht von einem `shared_ptr` verwaltet wird, wirft `std::bad_weak_ptr`; deshalb legen `client` und `server` ihre Implementierung immer mit `std::make_shared` an.

== Übersicht

#figure(
  table(
    columns: (1.3fr, auto, 1.5fr),
    table.header[Technik][Wo][Wozu],
    [Partielle Spezialisierung auf `R(Args...)`], [`procedure.h`], [Signatur in Ergebnis und Pack zerlegen],
    [`inline constexpr`], [`kv_api.h`, Tests], [ein Objekt über alle Übersetzungseinheiten],
    [`consteval`-Konstruktor], [`procedure.h`], [nur Namen mit statischer Lebensdauer],
    [Faltausdruck, `sizeof...`], [`procedure.h`], [Pack serialisieren, in fester Reihenfolge],
    [Ref-Qualifizierer `&&`], [`with_timeout`], [nur auf temporären Objekten, darf verschieben],
    [`decay_t`, `is_invocable_v`, `invoke_result_t`], [`server.h`], [Handler prüfen, Argumenttypen bilden],
    [eigene Merkmale per Spezialisierung], [`is_awaitable`, `awaitable_value`], [asynchrone Handler erkennen],
    [`if constexpr`], [`invoke`], [vier Fälle ohne ungültige Instanziierung],
    [Typlöschung], [`procedure_handler`, `any_io_executor`], [ein Typ für alle Handler und Executoren],
    [`shared_ptr<Handler>`], [`add_procedure`], [Handler kopierbar machen],
    [Completion Tokens, `async_result`], [`client.h`], [eine API für `co_await`, Future, Callback],
    [`std::variant`, `get_if`], [`protocol.h`], [Summentyp für Nachrichten],
    [benannte Initialisierer], [`protocol.cpp`, Tests], [lesbare Initialisierung von Strukturen],
    [heterogene Suche], [`server.cpp`], [Suche mit `string_view` ohne Kopie],
    [`error_category`, ADL, `is_error_code_enum`], [`error.h`], [`ec == remote::error::timed_out`],
    [Überlaufschutz bei `chrono`], [`deadline_after`], [große Fristen bedeuten „nie“],
    [Funktion als C-Callback], [`connection.cpp`], [Referenzfunktion für msgpack],
    [`scope_exit`], [`transact`], [Austragen auf jedem Weg],
    [`enable_shared_from_this`], [Implementierungen], [Selbstbesitz in Callbacks],
    [statische Coroutinen mit `self`], [`client_impl`, `server_impl`], [Besitz im Frame],
  ),
  caption: [C++-Techniken in `remote`.],
)

#fragen(
  [Wie zerlegt `procedure<int(int, int)>` seine Signatur, und welches Template der Standardbibliothek nutzt denselben Trick?],
  [Warum verhindert `consteval` einen hängenden `string_view`?],
  [Was bedeutet das `&&` hinter `with_timeout`, und warum darf die Methode deshalb verschieben?],
  [Warum ist der verworfene Zweig von `if constexpr` wichtig für `invoke`?],
  [Was braucht eine `unordered_map`, damit `find` mit einem `string_view` sucht?],
  [Wie findet `boost::system` die Funktion `remote::make_error_code`?],
)
