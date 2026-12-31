#import "../../../vorlage.typ": *

== Zu Kapitel 14: C++-Techniken <antworten-14>

#fa(1)[Wie wird der Name einer Prozedur Teil ihres Typs, und was muss ein Typ erfüllen, damit er Template-Argument sein kann?][
Der Name ist das erste Template-Argument, ein `fixed_string<N>`. Ein String-Literal wird über den impliziten `consteval`-Konstruktor dazu, und `N` leitet der Compiler aus dem Literal ab. Ein Klassentyp kann Template-Argument sein, wenn er strukturell ist: ein Literaltyp, dessen Basisklassen und Datenmember öffentlich, nicht `mutable` und selbst strukturell sind. Deshalb ist `value` öffentlich. Zwei Prozeduren mit verschiedenen Namen haben verschiedene Typen, und `name()` zeigt auf ein Objekt mit statischer Lebensdauer, das nicht hängen kann.
]

#fa(2)[Wie erkennt `narrowing` eine verengende Umwandlung, und warum macht eine gelöschte Überladung `add(1.5, 2)` unübersetzbar?][
`narrowing<From, To>` gilt, wenn `From` in `To` umwandelbar ist, `To[]{from}` aber nicht übersetzt: Die Elemente eines Arrays werden aus der Liste kopierinitialisiert, und Listeninitialisierung verbietet Verengung. Die gelöschte Überladung ist ein Template mit Weiterleitungsreferenzen und der Bedingung, dass mindestens ein Argument verengt. Für `add(1.5, 2)` passt sie genau, während die gewöhnliche Überladung `double` in `int` umwandeln müsste. Die Überladungsauflösung wählt also die gelöschte, und der Aufruf übersetzt nicht. Ohne Verengung fällt das Template wegen seiner Bedingung aus der Auswahl.
]

#fa(3)[Warum prüft `procedure` seine Typen mit `static_assert`, `add_procedure` den Handler aber mit einer Bedingung?][
Eine falsche Deklaration einer Prozedur ist immer ein Fehler, und in einem Klassen-Template gibt ein `static_assert` mit einem Concept die klarste Meldung. Bei `add_procedure` soll der Fehler dagegen prüfbar sein: Eine Bedingung nimmt die Überladung aus der Auswahl, ein requires-Ausdruck wird dann falsch, und `static_assert(!registrable<…>)` im Test prüft, dass ein falscher Handler oder ein reservierter Name nicht übersetzt. Ein `static_assert` im Rumpf wäre ein harter Fehler, den kein Test abfangen kann.
]

#fa(4)[Wie speichert `unique_function` einen Handler ohne Speicheranforderung, und warum muss der Handler dafür ohne Ausnahme verschiebbar sein?][
In einem Puffer von drei Zeigern im Objekt selbst, wenn der Handler hineinpasst, nicht stärker ausgerichtet ist als `std::max_align_t` und ohne Ausnahme verschiebbar ist; sonst auf dem Heap, mit einem Zeiger im Puffer. Eine Tabelle aus drei Funktionszeigern je Typ ruft auf, verschiebt und zerstört. Der Verschiebekonstruktor von `unique_function` ist `noexcept` und muss einen Handler im Puffer mitverschieben. Dürfte das werfen, könnte er sein Versprechen nicht halten. Ein Handler auf dem Heap wird dagegen nur als Zeiger verschoben.
]

#fa(5)[Was spricht bei `any_stream` für Typlöschung und gegen ein Template, und warum ist TCP davon ausgenommen?][
Ein Template zöge den Code der Verbindung in die Header und übersetzte ihn in jedem Programm für jeden Stromtyp neu. Mit Typlöschung bleibt er in der Bibliothek, und Verbindung, Sitzung und Client kennen nur einen Typ. Der Preis ist je Lese- und Schreibvorgang ein indirekter Aufruf und ein typgelöschter Handler, etwa fünf Prozent des Durchsatzes kleiner Aufrufe. Weil TCP der häufige Fall ist, hält `any_stream` einen `tcp::socket` direkt und ruft ihn ohne Umweg auf.
]

#fa(6)[Welche zugeordneten Eigenschaften eines Completion Handlers beachtet ein Aufruf, und wie ordnet `remote` selbst etwas zu?][
Den zugeordneten Executor: Dort wird der Handler aufgerufen, und dort bleibt Arbeit gemeldet, solange der Aufruf wartet. Den zugeordneten Allocator: Mit ihm wird der Zustand des Aufrufs angelegt, ohne eigenen mit dem wiederverwendenden Allocator von Asio. Den Cancellation Slot: terminaler und partieller Abbruch. Selbst ordnet `remote` zu, wenn ein Schritt auf dem Strand läuft: Dessen Handler meldet den Strand als seinen Executor und den Allocator des Aufrufers als seinen Allocator. Umgekehrt bindet `invoke_on` einen leeren Cancellation Slot, damit ein Abbruch auf dem Strand keinen Handler erreicht, der auf einem anderen Executor läuft.
]

#fa(7)[Was legt der `promise_type` von `generator` fest, und wie verbietet er `co_await`?][
Wie der Generator aus der Coroutine entsteht (`get_return_object`), dass sie träge startet (`initial_suspend` hält an) und am Ende stehen bleibt (`final_suspend`), wie ein Element in das `std::optional` kommt (`yield_value`) und dass eine Ausnahme gemerkt und von `next()` erneut geworfen wird. Weil `await_transform` gelöscht ist, wird jedes `co_await` im Rumpf zu einem Aufruf dieser Funktion und übersetzt nicht. `co_yield` geht über `yield_value` und bleibt erlaubt.
]

#fa(8)[Wie wird `error::timed_out` gleich `errc::timed_out`, und wer entscheidet, ob ein Fehler von Asio `retryable` ist?][
Die Kategorie von `remote::error` ordnet `timed_out` in `default_error_condition` der portablen Bedingung `errc::timed_out` zu, und der Vergleich eines Codes mit einer Bedingung fragt diese Zuordnung. Ob ein Fehler von Asio oder vom Betriebssystem `retryable` ist, entscheidet die Kategorie der Bedingung: `equivalent` der Kategorie von `remote::condition` prüft Codes jeder Kategorie, etwa `eof`, `connection_reset` oder `broken_pipe`. So muss Code, der erneut senden will, diese Codes nicht selbst kennen.
]
