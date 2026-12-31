#import "../../../vorlage.typ": *

== Zu Kapitel 13: Fehler <antworten-13>

#fa(1)[Welche drei Teile machen `remote::error` zu einem Fehlercode von `boost::system`, und welche Werte gehen über die Leitung?][
Eine Kategorie: `error_category()` liefert ein statisches Objekt mit dem Namen „remote“ und den Texten. Dazu `make_error_code(error)` im Namensraum `remote`, das `boost::system` per ADL findet, und die Spezialisierung `is_error_code_enum<remote::error>`, die die implizite Umwandlung erlaubt. Über die Leitung gehen `unknown_procedure` (4), `invalid_arguments` (5), `procedure_failed` (6), `overloaded` (10) und `shutting_down` (11), im Fehlerobjekt `[code, text]`. `msgid_in_use` (9) wird nicht mehr gemeldet (Abschnitt „Die Fehlercodes“).
]

#fa(2)[Was ist eine Fehlerbedingung, wie entscheidet `remote`, ob ein Code zu `retryable` oder `not_executed` gehört, und was unterscheidet das von `default_error_condition`?][
Eine Fehlerbedingung benennt eine Klasse von Fehlern; ein Vergleich eines Codes mit ihr fragt beide Kategorien, ob der Code dazugehört. Die Kategorie von `remote::condition` entscheidet in `equivalent()` für Codes jeder Kategorie: Ein Code gehört dazu, wenn er in der Liste der Bedingung steht, auch unter Asios Namen für Codes des Betriebssystems. Er kann zu beiden, einer oder keiner gehören (@tab-bedingungen). `default_error_condition` ordnet dagegen jedem Code von `remote` aus Sicht seiner eigenen Kategorie genau eine portable Bedingung zu, etwa `timed_out` → `errc::timed_out`. Zwei Codes verschiedener Kategorien werden dadurch nicht gleich (@kap-fehler-bedingungen).
]

#fa(3)[Warum ist `timed_out` zwar `retryable`, aber nicht `not_executed`, und welche Regel folgt daraus für das erneute Senden?][
Ein neuer Versuch kann gelingen, aber eine Zeitüberschreitung lässt offen, ob die Gegenseite den Aufruf ausgeführt hat; verspätet war nur die Antwort. Dasselbe gilt für Transportfehler. Erneut gesendet wird deshalb nur, was `retryable` ist und zugleich idempotent (`remote::idempotent`) oder `not_executed`. Ein nicht idempotenter Aufruf endet nach einer Zeitüberschreitung mit `timed_out`; einer, der mit `not_connected` scheiterte, wird erneut gesendet (`call_state::retry`, @kap-client-wiederholen).
]

#fa(4)[Welche Fehler treffen einen einzelnen Aufruf, welche alle Aufrufe einer Verbindung, und was sieht ein Client, dessen Server eine zu große Nachricht bekommt?][
Einen Aufruf: `not_connected`, `timed_out`, ein Abbruch mit `operation_aborted`, `invalid_result` und alle Fehler der Gegenseite (4, 5, 6, 10, 11). Alle Aufrufe der Verbindung: Transportfehler beim Lesen oder Schreiben, `protocol_error`, `message_too_large`, `too_many_refusals` und, bei Speichermangel oder einer fremden Ausnahme des Stroms, `not_enough_memory` und `io_error`. Sie beenden `session::run`, und `fail_pending_calls` gibt den Grund an alle wartenden Aufrufe und Streams weiter, auf beiden Seiten. Bekommt der Server eine zu große Nachricht, kann er nicht antworten, denn ohne gültige Nachricht gibt es keine Nachrichten-ID. Er schließt die Verbindung, und die Aufrufe des Clients scheitern mit einem Transportfehler wie `eof` oder `connection_reset` (@tab-fehler, Abschnitt „Fehler ganzer Verbindungen“).
]

#fa(5)[Wann weist eine Seite einen Aufruf mit `overloaded` ab, wann mit `shutting_down`, und warum darf ein Aufrufer beide erneut senden?][
Mit `overloaded`, wenn sie schon `max_in_flight` Aufrufe bearbeitet und nur weiterliest, weil sie selbst auf Antworten oder Kredit wartet; sonst hörte sie einfach auf zu lesen. Mit `shutting_down`, wenn sie ausläuft, etwa bei `async_stop`; dann weist sie jede neue Anfrage ab. In beiden Fällen lief der Handler nicht. Beide Codes sind `retryable` und `not_executed`, also darf der Aufruf auch ohne `remote::idempotent` erneut gesendet werden. Eine Benachrichtigung in derselben Lage wird verworfen (Abschnitt „Abgewiesene Aufrufe: `overloaded` und `shutting_down`“).
]

#fa(6)[Wie kommt der Text einer Ausnahme aus einem Handler beim Aufrufer an, und warum übernimmt `make_exception` nur fünf Codes?][
`serve_request` fängt die Ausnahme und schickt mit `pack_error` das Fehlerobjekt mit dem Code 6 und dem Text von `what()`. Beim Aufrufer macht `make_exception` daraus eine `system_error` mit `procedure_failed` und diesem Text, die als `exception_ptr` über das Token ankommt; `what()` lautet dann etwa „division by zero: procedure failed [remote:6]“. Übernommen werden nur die fünf Codes, die `remote` selbst sendet, alles andere wird `procedure_failed`. So kann die Gegenseite keinen Code melden, den nur diese Seite feststellen kann: Ein übernommenes `not_connected` ließe diese Seite glauben, der Aufruf sei nicht ausgeführt, und ihn womöglich erneut senden, obwohl der Handler lief.
]

#fa(7)[Welche Fehler im Programm meldet schon der Compiler, welche eine `std::logic_error`, und welche Fehler beim Einrichten kommen als `system_error`?][
Der Compiler: Handler, die nicht zur Prozedur passen, Namen mit dem Präfix „remote.“, Typen, die msgpack nicht serialisieren kann, und eine Stream-Prozedur, die mit `async_call` aufgerufen oder als Benachrichtigung gesendet wird. Eine `std::logic_error`, synchron: eine Prozedur doppelt oder zu spät registriert, ein zweites `start()`, `serve()` vor `start()`, `local_endpoint()` ohne TCP-Endpunkt, `async_next` auf einem leeren Stream. Als `system_error`: das Binden im Konstruktor des Servers, etwa an einen belegten Port, und das Verbinden über `async_connect` (Abschnitt „Fehler beim Einrichten“).
]

#fa(8)[Wo verschluckt `remote` Fehler absichtlich, und warum?][
Bei Benachrichtigungen, denn sie haben keine Antwort: `notify` meldet nichts, und die Gegenseite verschluckt Ausnahmen ihrer Handler und verwirft Benachrichtigungen am Limit. Bei Nachrichten, die niemandem gehören, etwa späten Antworten oder einem `remote.cancel` für eine beantwortete Anfrage; die Verbindung läuft weiter. Beim Annehmen und Wiederverbinden, die es später erneut versuchen. Bei Speichermangel in `noexcept`-Funktionen, wo dann etwa ein `remote.cancel` oder Kredit nicht gesendet wird. Und in `~client` und `~server`, weil ein Destruktor nicht werfen darf. Leere `catch`-Blöcke tragen ein `NOLINT(bugprone-empty-catch)` mit Begründung (Abschnitt „Stille Fehler“).
]

#fa(9)[Mit welchem Grund scheitern die Aufrufe einer Verbindung, deren Schreiben scheitert, und mit welchem bei Speichermangel? Warum nicht mit `operation_aborted` und `protocol_error`?][
Scheitert ein Schreibvorgang auf offener Verbindung, merkt sich die Verbindung den Fehler und schließt sich. Ein wartendes Lesen endet dann nur deshalb mit `operation_aborted`, und die Sitzung meldet statt dessen den Fehler des Schreibens, etwa `broken_pipe`. `operation_aborted` gehört zu keiner Bedingung und sähe aus wie ein Abbruch mit Absicht; `broken_pipe` ist `retryable`, und ein idempotenter Aufruf wird erneut gesendet. Eine Ausnahme, die keine `system_error` ist, übersetzt `error_code_for`: `bad_alloc` in `errc::not_enough_memory`, alles andere in `errc::io_error`. `protocol_error` gäbe der Gegenseite die Schuld an etwas, das diese Seite traf. Bis 0.4.0 war es so (F36, F37; Abschnitt „Fehler ganzer Verbindungen“).
]
