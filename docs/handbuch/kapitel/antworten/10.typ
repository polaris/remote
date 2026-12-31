#import "../../../vorlage.typ": *

== Zu Kapitel 10: Streams <antworten-10>

#fa(1)[Woran erkennt der Compiler eine Stream-Prozedur, und welche Fehler weist er ab, bevor etwas läuft?][
Am Ergebnistyp `remote::stream<T>` in der Signatur von `procedure`, den `is_stream` erkennt. `procedure` verlangt mit `procedure_result`, dass `T` ein `owning_value` ist, also serialisierbar und Besitzer seiner Daten, und lässt keinen Stream als Argument zu; `stream<T>` prüft `owning_value<T>` zusätzlich mit einem `static_assert`. `add_procedure` nimmt über `handler_for` und `serves_result` nur einen Handler, der einen `generator<U>` oder ein Awaitable davon liefert, wobei `U` in `T` konvertierbar sein muss. `async_call`, `call` und `notify` weisen Stream-Prozeduren mit einem `static_assert` ab; gelesen wird ein Stream nur mit `open` (@kap-streams-aussen).
]

#fa(2)[Warum hält ein `generator` am Anfang und am Ende an, und was ginge schief, wenn er am Ende nicht anhielte?][
Am Anfang, damit er träge ist: Der Handler gibt ihn zurück, ohne dass ein Element entsteht, und der Körper läuft erst, wenn die Sitzung das erste Element verlangt. Am Ende, damit der Rahmen bestehen bleibt, bis der Generator ihn zerstört; `done()` zeigt dann, dass der Körper fertig ist, und `next()` liefert `std::nullopt`. Liefe die Coroutine am Ende aus, zerstörte sie ihren Rahmen selbst. Das Handle im Generator zeigte ins Leere, `done()` ließe sich nicht mehr fragen, und der Destruktor des Generators zerstörte den Rahmen ein zweites Mal (@kap-streams-generator).
]

#fa(3)[Warum kann der Körper eines Generators kein `co_await` enthalten, und was tut ein Handler, der vor dem ersten Element warten muss?][
`promise_type::await_transform` ist gelöscht. Der Compiler ruft es für jedes `co_await` im Körper auf, also übersetzt ein solcher Körper nicht. Dahinter steht die Entscheidung für einen synchronen Generator: Die Sitzung zieht die Elemente mit `next()`, der Körper läuft im Aufruf von `next()` und hat keinen Executor; Warten auf Kredit, Senden und Abbruch bleiben in der Sitzung. Ein Handler, der vorher warten muss, gibt `boost::asio::awaitable<remote::generator<T>>` zurück: Er wartet in seiner eigenen Coroutine und liefert danach den Generator, wie `gated_count` im Test. Wer lange rechnet, registriert den Handler mit einem Executor, auf dem dann auch jeder Schritt des Generators läuft (@kap-streams-generator, @kap-streams-schreiber).
]

#fa(4)[Warum darf ein Generator auf die Argumente seines Aufrufs verweisen, und wann geht das schief?][
Die Argumente liegen als Tupel im Rahmen von `invoke_stream`, und `call_handler` übergibt dem Handler Referenzen auf die Elemente dieses Tupels. `invoke_stream` wartet auf `send_items`, dem der Generator gehört; der Rahmen mit den Argumenten endet also erst, wenn der Generator zerstört ist (@abb-stream-rahmen). Für Handler auf einem Executor gilt dasselbe mit dem Rahmen von `invoke_stream_on`. Schief geht es, wenn die Referenz nicht bis ins Tupel reicht: Nimmt der Handler sein Argument als Wert und reicht dem Generator eine Referenz darauf weiter, verweist der Generator auf eine Kopie, die mit der Rückkehr des Handlers stirbt.
]

#fa(5)[Mit Fenster 4 erzeugt ein endloser Generator zunächst 5 Elemente, nach dem ersten abgenommenen Element immer noch 5, nach dem zweiten 7. Woher kommt jede dieser Zahlen?][
Mit der Anfrage gewährt der Leser 4 Elemente Kredit. Der Schreiber erzeugt und sendet die Elemente 0 bis 3 und erzeugt dann Element 4, bevor er auf Kredit wartet, denn `send_items` erzeugt zuerst und wartet danach: Fenster plus eins, also 5. Nimmt der Leser ein Element ab, ist `consumed` 1 und damit kleiner als das halbe Fenster; `grant_credit` sendet nichts, und es bleibt bei 5. Nach dem zweiten Element ist `consumed` 2, der Leser sendet `remote.credit` mit 2. Der Schreiber sendet das wartende Element 4, erzeugt und sendet 5, erzeugt 6 und wartet wieder: 7 (@tab-kredit-zaehler).
]

#fa(6)[Warum regelt `remote` das Tempo eines Streams mit Kredit statt mit dem Gegendruck von TCP?][
Erstens teilen sich alle Aufrufe und Streams beider Richtungen die Verbindung. Hörte der Leser für einen langsamen Stream auf zu lesen, stünde alles andere still, auch die Antworten auf seine eigenen Aufrufe, die er braucht, um weiterzukommen. Zweitens wartet `connection::send` nicht, es reiht nur ein: Ein stockendes TCP hielte den Generator nicht an, sondern ließe die Warteschlange des Schreibers wachsen. Drittens wirkt der Kredit genau dort, wo der Schreiber das nächste Element senden will, in `wait_for_credit`, und begrenzt den Puffer des Lesers auf ein Fenster. Gegen einen Leser, der Kredit gewährt und nicht liest, schützt seit nach 0.4.0 zusätzlich ein Fenster für das Schreiben (F41). Der Preis sind Kredit-Nachrichten, gebündelt bei halbem Fenster (@kap-streams-kredit).
]

#fa(7)[Warum gehen Anfrage und erster Kredit im selben Puffer hinaus, und was passiert, wenn ein Schreiber mehr Elemente sendet, als er Kredit hat?][
Damit beide hinausgehen oder keiner. Mit zwei Aufrufen von `send` könnte der zweite scheitern, etwa weil der Speicher ausgeht, nachdem die Anfrage schon eingereiht ist; `start_stream` würfe dann und gäbe die Nachrichten-ID frei, obwohl die Gegenseite den Stream bedient, und ein späterer Aufruf mit derselben ID bekäme dessen Antwort. Kommt ein Element, obwohl `outstanding` null ist, scheitert der Stream mit `protocol_error`. Die Sitzung trägt ihn aus, behält aber den Eintrag in `calls_`, bis die Antwort die ID freigibt, und sendet `remote.cancel`. Die Elemente davor bekommt der Leser noch, und die Verbindung bleibt offen (@kap-streams-kredit).
]

#fa(8)[Warum wartet ein Stream auch auf das Schreiben seiner Elemente, obwohl der Leser ihm Kredit gewährt hat, und warum weckt ihn erst das letzte geschriebene Element?][
Den Kredit gewährt die Gegenseite, und er sagt nicht, ob sie auch liest. Gewährt sie viel und liest nichts, kommen die Schreibvorgänge nicht voran, und `connection::send` reiht trotzdem ein; bis nach 0.4.0 wuchs die Warteschlange dann ohne Grenze, und ein endloser Generator auf dem Strand gab diesen nie ab (F41). Deshalb warten höchstens `stream_window` Elemente eines Streams ungeschrieben, das Fenster dieser Seite. Jedes trägt eine Kopie eines Tokens in `keep_alive`, und die Verbindung gibt sie frei, wenn die Nachricht geschrieben oder verworfen ist; `use_count()` zählt so die ungeschriebenen Elemente. Ein `shared_ptr` ruft seinen Deleter erst, wenn die letzte Kopie fort ist, und eine einzelne Kopie zu verlieren meldet niemand. Darum weckt erst das letzte Element, und ein Stream mit vollem Fenster wartet, bis alle geschrieben sind. Das kostet wenig, weil das, was sich während eines Schreibvorgangs ansammelt, ohnehin zusammen hinausgeht.
]

#fa(9)[Was unterscheidet ein abgebrochenes `async_next` von einem, dessen Zeitgrenze abläuft, und warum unterstützt `async_next` den totalen Abbruch, `async_call` aber nicht?][
Ein abgebrochenes `async_next` endet mit `operation_aborted`, nimmt kein Element und lässt den Stream, wie er war; das nächste `async_next` liest weiter. Läuft die Zeitgrenze ab, gibt `time_out` den Stream auf wie einen Aufruf, der zu lange braucht: Es sendet `remote.cancel`, und der Stream endet mit `timed_out`, das jedes weitere `async_next` meldet. Der totale Abbruch verspricht, dass die abgebrochene Operation keine Wirkung hatte. Für `async_next` stimmt das, denn es nimmt bei einem Abbruch kein Element; ist eines schon da, gewinnt `poll`, und die Operation endet regulär mit dem Element. `async_call` kann es nicht versprechen, weil die Gegenseite den Handler vielleicht schon ausgeführt hat; es unterstützt nur den terminalen und den partiellen Abbruch (@kap-streams-leser).
]
