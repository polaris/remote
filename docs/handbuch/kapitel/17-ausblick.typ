#import "../../vorlage.typ": *

// The tables are long: let them break.
#show figure.where(kind: table): set block(breakable: true)

= Grenzen und Ausblick <kap-ausblick>

In 0.3.0 endete dieses Kapitel mit fünf bewussten Grenzen und einer Liste von Erweiterungen aus dem Lernleitfaden „remote, Inside Out“. Mit 0.4.0 ist beides abgearbeitet: Jede Grenze ist behoben, der Gegendruck bis auf eine Lücke, und jede Erweiterung ist gebaut. Dieses Kapitel zeigt zuerst, wie, und nennt dann die Grenzen, die 0.4.0 hat, jede mit einem Weg, sie zu beheben. Danach folgen neue Erweiterungen zum Lernen und ein Lernpfad durch das Handbuch.

== Was aus den Grenzen von 0.3.0 wurde

#figure(
  table(
    columns: (0.8fr, 1.7fr, auto),
    table.header[Grenze in 0.3.0][Lösung in 0.4.0][Kap.],
    [Kein Gegendruck], [Höchstens `max_in_flight` eingehende Aufrufe. An der Grenze liest die Sitzung nicht weiter; wartet sie selbst auf Antworten, liest sie weiter und lehnt mit `overloaded` ab. Eine Antwort zählt, bis sie geschrieben ist, sodass ein Peer, der nicht liest, keine Antworten aufstauen kann; eine Lücke bleibt bei Ablehnungen. Streams bremsen ihren Generator über Kredit.], [#ref(<kap-sitzung-gegendruck>, supplement: none), #ref(<kap-streams-kredit>, supplement: none)],
    [Synchrone Handler blockieren ihre Verbindung], [`add_procedure(proc, executor, handler)` führt einen synchronen Handler auf einem eigenen Executor aus; Umwandeln der Argumente und Antworten bleiben auf dem Strand.], [#ref(<kap-server-executor>, supplement: none)],
    [Kein TLS, nur TCP], [Das Concept `async_stream` beschreibt, was eine Verbindung braucht. `any_stream` löscht den Typ und hält TCP direkt; `server::serve` und `client::attach` nehmen jeden verbundenen Strom: TLS nach dem Handshake, Unix-Domain-Sockets, eine In-Memory-Pipe.], [#ref(<kap-verbindung-strom>, supplement: none), #ref(<kap-verbindung-pipe>, supplement: none)],
    [Nur der Client fragt], [Eine Sitzung bedient beide Enden. Der Client bedient eigene Prozeduren, Handler rufen über `context::peer()` zurück, und ein Peer hält seine Sitzung nur schwach, sodass keine Zyklen entstehen.], [#ref(<kap-sitzung>, supplement: none), #ref(<kap-peer>, supplement: none)],
    [Verengende Umwandlungen beim Binden], [Das Concept `narrowing` und eine gelöschte Überladung von `operator()` lehnen `add(1.5, 2)` ab.], [#ref(<kap-techniken>, supplement: none)],
  ),
  caption: [Die Grenzen von 0.3.0 und ihre Lösung.],
)

Die Lösungen folgen meist dem Weg, den das Kapitel in 0.3.0 skizziert hatte, mit zwei lehrreichen Abweichungen. Beim Gegendruck genügte es nicht, das Lesen anzuhalten: Eine Seite, die selbst auf Antworten oder auf Kredit für einen Stream wartet, muss weiterlesen, weil nur die Leseschleife beides zustellt, sonst blockieren sich zwei Seiten, die einander zurückrufen. Deshalb lehnt sie dann ab, statt anzuhalten (E39 in @kap-entscheidungen), und gerade diese Ablehnungen sind die Lücke, die geblieben ist. Und die Prüfung auf Verengung, die 0.3.0 als `Args{std::declval<T>()}` vorschlug, legt stattdessen ein Array `To[]{from}` an: Dessen Elemente werden kopierinitialisiert wie die Parameter einer Funktion, sodass Konstruktoren mit `std::initializer_list` das Ergebnis nicht verfälschen.

Auch die Erweiterungen aus 0.3.0 sind gebaut. Die Tabelle nennt, was man an jeder lernt und wo sie beschrieben ist.

#figure(
  table(
    columns: (1.3fr, 1.5fr, auto, auto),
    table.header[Erweiterung][Was man lernt][Version][Kap.],
    table.cell(colspan: 4, text(weight: "bold")[Leicht]),
    [Allokationen von msgpack mit `unpack_limit` begrenzen], [Interna von msgpack, Tests auf Byte-Ebene], [0.3.0], [#ref(<kap-verbindung-grenzen>, supplement: none)],
    [Doppelte Registrierung und zweites `start()` ablehnen], [Invarianten durchsetzen], [0.3.0], [#ref(<kap-server>, supplement: none)],
    [Heterogene Suche in der Handler-Tabelle], [transparenter Hash, Lebensdauer von `string_view`], [0.3.0], [#ref(<kap-techniken>, supplement: none)],
    [`std::formatter<remote::error>`], [`<format>` erweitern], [0.4.0], [#ref(<kap-techniken>, supplement: none)],
    [Fehlerbedingungen wie „wiederholbar“], [Fehlercode gegen Fehlerbedingung], [0.4.0], [#ref(<kap-fehler-bedingungen>, supplement: none)],
    [`client` und `server` verschiebbar machen oder begründen, warum nicht], [Fünferregel, Zustand nach dem Verschieben], [begründet], [#ref(<kap-architektur-pimpl>, supplement: none)],
    [Eingebaute Prozedur `remote.procedures`], [die eigene API benutzen], [0.4.0], [#ref(<kap-server-introspektion>, supplement: none)],
    table.cell(colspan: 4, text(weight: "bold")[Mittel]),
    [Concepts statt `static_assert`], [`handler_for`, Verengung ablehnen, Concepts gegen SFINAE], [0.4.0], [#ref(<kap-techniken>, supplement: none)],
    [Nachrichten-IDs auf dem Strand vergeben, Kopf der Anfrage dort packen], [was auf welchem Thread läuft], [0.4.0], [#ref(<kap-sitzung-ausgehend>, supplement: none)],
    [Gegendruck: Lesen ab N laufenden Aufrufen anhalten], [Flusskontrolle mit Coroutinen], [0.4.0], [#ref(<kap-sitzung-gegendruck>, supplement: none)],
    [Schreibvorgänge bündeln, mit Benchmark], [Lebensdauer von Puffern, sammelndes Schreiben], [0.4.0], [#ref(<kap-verbindung-senden>, supplement: none), #ref(<kap-werkzeuge-benchmark>, supplement: none)],
    [`async_stop(token)`, das laufende Handler abwartet], [eigene Operationen mit Token schreiben], [0.4.0], [#ref(<kap-server-stopp>, supplement: none)],
    [Optionaler Parameter `remote::context &` für Handler], [nach der Signatur zur Übersetzungszeit verzweigen], [0.4.0], [#ref(<kap-peer-kontext>, supplement: none)],
    [Synchrone Handler auf einem `thread_pool`], [Executoren wechseln], [0.4.0], [#ref(<kap-server-executor>, supplement: none)],
    [libFuzzer für `parse_message` und `receive`], [Fuzzing mit Sanitizern; findet F1 in einer Sekunde], [0.4.0], [#ref(<kap-werkzeuge-fuzzing>, supplement: none)],
    [`std::function` und `shared_ptr` ersetzen], [eigene Typlöschung mit kleinem Puffer], [0.4.0], [#ref(<kap-techniken>, supplement: none)],
    [Referenzen nur für große Werte], [Lebensdauer von Puffern in msgpack], [0.3.0], [#ref(<kap-verbindung-referenzen>, supplement: none)],
    table.cell(colspan: 4, text(weight: "bold")[Schwer]),
    [Abbruch über die Leitung mit `remote.cancel`], [Cancellation Slots und Typen, `cancellation_signal`], [0.4.0], [#ref(<kap-sitzung-abbruch>, supplement: none)],
    [Transport über ein Concept], [TLS, Unix-Sockets; Polymorphie zur Übersetzungs- oder Laufzeit], [0.4.0], [#ref(<kap-verbindung-strom>, supplement: none)],
    [Bidirektionales RPC mit einer Sitzung für beide Enden], [Besitzzyklen, `weak_ptr`], [0.4.0], [#ref(<kap-peer>, supplement: none)],
    [Ergebnisse als Strom, `procedure<"name", stream<T>(Args...)>`], [eigener `promise_type`, Kredit], [0.4.0], [#ref(<kap-streams>, supplement: none)],
    [Namen zur Übersetzungszeit, `procedure<"add", int(int, int)>`], [Klassentypen als Template-Argumente, `fixed_string`, doppelte Namen ablehnen], [0.4.0], [#ref(<kap-techniken>, supplement: none)],
    [`async_compose` statt `co_spawn` in `async_call`], [zugeordneter Executor, Allocator und Cancellation Slot], [0.4.0], [#ref(<kap-client-op>, supplement: none)],
    [Erneut verbinden, erneut senden für idempotente Prozeduren], [Zustandsmaschinen in Coroutinen; `timed_out` heißt nicht „nicht ausgeführt“], [0.4.0], [#ref(<kap-client-wiederholen>, supplement: none), #ref(<kap-client-wiederverbinden>, supplement: none)],
  ),
  caption: [Die Erweiterungen aus 0.3.0 und wo sie stehen.],
)

== Grenzen nach 0.4.0

Die folgenden Grenzen sind bis auf zwei bewusst: Jede hätte die Bibliothek größer gemacht, als ihr Zweck verlangt. Kredit ohne Grenze und Ausnahmen beim Starten eines Lesevorgangs dagegen sind offene Funde. Die Ablehnungen ohne Grenze, die in 0.4.0 hier standen, sind seither behoben (F34, @kap-sitzung-ablehnungen). Jede Grenze lässt sich beheben, und jede Lösung ist ein gutes Lernprojekt.

=== Streams nur in eine Richtung

Ein Stream trägt Ergebnisse vom bedienenden Handler zum Aufrufer. Argumente können keine Streams sein; die Klasse `procedure` lehnt sie ab (@kap-streams). Wer große Daten hochladen will, muss sie in Aufrufe zerlegen. *Lösung:* ein Argument vom Typ `stream<T>`, das der Aufrufer aus einem Generator speist und der Handler liest. Auf der Leitung genügen `remote.item` und `remote.credit` in der Gegenrichtung, mit derselben Nachrichten-ID. Die Sitzung müsste für einen eingehenden Aufruf Elemente annehmen und Kredit gewähren, und die Lebensdauer des Streams hinge am Handler statt am Aufrufer.

=== Generatoren können nicht warten

Ein `generator` verbietet `co_await` (@kap-techniken). Ein Handler kann vor dem ersten Element warten, indem er `awaitable<generator<U>>` zurückgibt, aber nicht zwischen zwei Elementen. Wer für jedes Element etwas Asynchrones tun muss, etwa eine Datenbank fragen, muss vorher alles holen oder blockieren, dann auf einem eigenen Executor. *Lösung:* ein asynchroner Generator, dessen nächstes Element selbst eine Operation ist, auf die die Sitzung wartet. Asio hat mit `experimental::coro` einen solchen Typ; der eigene Promise-Typ müsste `await_transform` erlauben und festlegen, auf welchem Executor der Generator weiterläuft.

=== Wiederverbinden nur über `async_connect`

Der Client verbindet sich nur neu mit dem Endpunkt oder Hostnamen, mit dem er sich über `async_connect` verbunden hat, also über TCP. Einen Strom, den `attach` bekam, etwa eine TLS-Verbindung nach dem Handshake oder einen Unix-Domain-Socket, kann er nicht neu herstellen (@kap-client-wiederverbinden). Aufrufe über Peers, Streams und Benachrichtigungen werden ohnehin nicht erneut gesendet (E56). *Lösung:* eine Fabrik für Verbindungen, eine asynchrone Funktion, die einen neuen verbundenen Strom liefert, etwa „TCP verbinden, dann TLS-Handshake“, und die die Coroutine des Wiederverbindens aufruft. Dazu muss man eine asynchrone Funktion mit Completion Token typlöschen, etwa mit `any_completion_handler`.

=== Kredit ohne Grenze

Einen Stream bremst allein der Kredit, den sein Leser gewährt (@kap-streams-kredit). Ein einzelnes `remote.credit` kann bis zu 2#super[32] − 1 Elemente erlauben, mehrere zusammen bis 2#super[64] − 1. Gewährt eine Gegenseite so viel und liest dann nichts, reiht `send_items` Elemente ein, solange der Generator welche liefert: `wait_for_credit` kehrt sofort zurück, solange Kredit da ist, und nichts wartet darauf, dass die Elemente auch geschrieben werden. Läuft der Generator auf dem Strand der Verbindung und endet nie, hält die Schleife zudem nie an, denn weder der Generator noch das Warten auf Kredit noch das Einreihen gibt den Strand ab. Ein Generator auf einem eigenen Executor (@kap-server-executor) gibt ihn bei jedem Element ab, die Queue wächst aber ebenso. Anders als die Ablehnungen kostet das die Gegenseite nicht einmal viele Anfragen: ein Aufruf, ein Kredit, dann Schweigen (F41 in @kap-entscheidungen). *Lösung:* Elemente zählen, bis sie geschrieben sind, über ein Token in `keep_alive` wie die Ablehnungen, und vor dem nächsten Element warten, solange mehr als ein Fenster ungeschrieben in der Queue steht. Daran lernt man, dass Kredit Gegendruck zwischen Anwendungen ist und den Gegendruck des Transports nicht ersetzt.

=== Ausnahmen beim Starten eines Lesevorgangs

Die Leseschleife fängt jede Ausnahme und beendet damit die Sitzung geordnet (@kap-fehler-verbindung). Eine Ausnahme aus dem Starten eines Lesevorgangs erreicht sie aber nicht. Bei `co_await` startet Asio die Operation erst, wenn die Coroutine angehalten ist, in `awaitable_frame_base::resume()` nach `coro_.resume()`, außerhalb ihres Rumpfs. Wirft der Strom dabei, etwa `bad_alloc`, verlässt die Ausnahme `run()` des `io_context`. Die Leseschleife wird nie fortgesetzt: Sie schließt die Verbindung nicht, lässt keinen wartenden Aufruf scheitern und gibt keinen Grund zurück (F42 in @kap-entscheidungen). Ein Test, dessen Strom beim zweiten Lesen warf, zeigte das bei der Arbeit an F37; geprüft wird F37 deshalb über einen Schreibvorgang, den das Verteilen startet. *Lösung:* `any_stream` fängt Ausnahmen beim Starten einer Operation und schließt die Operation mit einem Fehlercode ab, den `error_code_for` liefert. Dabei lernt man, wo bei Coroutinen von Asio der Rumpf endet und die Maschinerie beginnt, und wie man eine Operation abschließt, deren Handler schon verschoben sein kann.

=== Keine Grenze für eigene Aufrufe

Der Gegendruck schützt eine Seite vor dem, was die Gegenseite schickt, nicht vor sich selbst. Eigene Aufrufe stehen ohne Schranke in der Schreib-Queue der Verbindung: Wer schneller aufruft, als die Gegenseite liest, füllt den eigenen Speicher. *Lösung:* eine Option für die Zahl eigener Aufrufe in Bearbeitung, an deren Grenze `async_call` wartet, bis ein Platz frei wird, wie an einem asynchronen Semaphor. Dabei lernt man, wie Wartende fair bedient werden und wie Abbruch und Fristen schon für das Warten auf den Platz gelten. Eine Obergrenze für die ganze Schreib-Queue bremste auch eigene Aufrufe, unterschiede aber nicht, wessen Nachrichten warten. Deshalb zählen die Ablehnungen in einem eigenen Budget (E61).

=== Fristen bleiben lokal

Eine Frist kennt nur der Aufrufer. Läuft sie ab, schickt er `remote.cancel`, und erst dann bricht die Gegenseite den Handler ab (@kap-sitzung-abbruch). Ein Handler kann nicht vorher entscheiden, ob sich die Arbeit noch lohnt. *Lösung:* eine Erweiterung, die die verbleibende Zeit mitschickt, etwa eine Benachrichtigung `remote.deadline` mit Nachrichten-ID und Dauer vor der Anfrage, und `context::deadline()` im Handler. Weil die Uhren zweier Rechner nicht übereinstimmen, wäre es eine Dauer und keine Uhrzeit, und die Laufzeit über das Netz verkürzte sie unbemerkt.

=== Eine feste Handler-Tabelle

Prozeduren werden vor dem Start registriert, beim Client vor dem Verbinden. Danach ist die Tabelle eingefroren, und jede Sitzung hält sie als `shared_ptr<const handler_table>` (@kap-server-typloeschung). Prozeduren zur Laufzeit hinzuzufügen oder zu entfernen geht nicht. *Lösung:* Kopieren beim Schreiben: Eine Änderung baut unter einem Mutex eine neue Tabelle und veröffentlicht sie über `std::atomic<std::shared_ptr<const handler_table>>`. Die Sitzungen holen die Tabelle je Aufruf statt einmal beim Start, und laufende Aufrufe behalten die alte, bis sie fertig sind.

=== Introspektion nennt nur Namen

`remote.procedures` liefert die Namen der Prozeduren, nicht ihre Signaturen (@kap-server-introspektion). Ein Werkzeug weiß also nicht, wie es eine Prozedur aufrufen müsste. *Lösung:* eine Beschreibung der Signatur, die zur Übersetzungszeit aus den Typen entsteht, etwa `"int(int, int)"` oder ein Schema im msgpack-Format. C++20 kennt keine Reflexion, also bräuchte jeder Typ ein Merkmal, das ihn beschreibt; eigene Strukturen könnten es über `MSGPACK_DEFINE` hinaus angeben.

=== Wenig Einblick im Betrieb

`remote` schreibt kein Log und zählt nichts. Abgewiesene Aufrufe sieht nur die Gegenseite, verworfene Benachrichtigungen niemand, und eine Verbindung, die wegen zu vieler Ablehnungen endet, nur, wer auf ihr gerade einen Aufruf wartet: Ist eine Seite an ihrer Grenze und wartet selbst auf Antworten, verwirft sie Benachrichtigungen über der Grenze, weil sie niemandem einen Fehler melden kann. Auch der Kontext eines Aufrufs sagt nichts über die Gegenstelle, weder ihre Adresse noch eine Identität aus TLS. *Lösung:* ein Beobachter in den Optionen, mit Rückrufen für Ereignisse wie „Aufruf abgewiesen“, „Benachrichtigung verworfen“ oder „Verbindung beendet, mit Grund“, und eine Möglichkeit, einer Sitzung beim Annehmen Daten mitzugeben, die der Kontext weiterreicht. Die Kunst liegt darin, dass beides nichts kostet, wenn es niemand benutzt, und dass klar ist, auf welchem Strand ein Rückruf läuft.

== Erweiterungen zum Lernen

Jeder Eintrag nennt das Thema, das man beim Bauen lernt. Die schweren Einträge entsprechen den Grenzen im vorigen Abschnitt.

#figure(
  table(
    columns: (1.3fr, 1.5fr),
    table.header[Erweiterung][Was man lernt],
    table.cell(colspan: 2, text(weight: "bold")[Leicht]),
    [Peers ordnen und hashen, um sie in Mengen zu sammeln], [`owner_before`, `std::owner_less`; `std::owner_hash` aus C++26],
    [`kv_store` um Abonnements erweitern: Der Server meldet Änderungen allen, die zuhören], [Peers halten, ohne Verbindungen festzuhalten; Benachrichtigungen an viele],
    [Zähler für abgewiesene Aufrufe und verworfene Benachrichtigungen, abrufbar über eine eingebaute Prozedur], [Zustand auf dem Strand ohne Lock; die eigene API benutzen],
    [`kv_store` zusätzlich über einen Unix-Domain-Socket anbieten], [`server::serve`, das Concept `async_stream`, Akzeptoren für lokale Endpunkte],
    table.cell(colspan: 2, text(weight: "bold")[Mittel]),
    [Elemente eines Streams bis zu ihrem Schreiben zählen (F41)], [vollständiger Gegendruck: jede Nachricht zählen, die eine Seite auf fremden Anstoß schreibt],
    [Ausnahmen beim Starten einer Operation in Fehlercodes verwandeln (F42)], [wo bei Coroutinen von Asio der Rumpf endet; Ausnahmesicherheit beim Typlöschen],
    [Eine Grenze für eigene Aufrufe in Bearbeitung], [asynchrone Semaphoren, Fairness, Abbruch beim Warten],
    [Eine Fabrik für Verbindungen, damit auch TLS und Unix-Domain-Sockets wieder verbinden], [asynchrone Funktionen typlöschen, `any_completion_handler`],
    [Handler zur Laufzeit hinzufügen und entfernen], [Kopieren beim Schreiben, `std::atomic<std::shared_ptr>`],
    [Ein Beobachter für Ereignisse in den Optionen], [Schnittstellen ohne Kosten bei Nichtgebrauch; auf welchem Executor Rückrufe laufen],
    [Signaturen in `remote.procedures`], [Typen zur Übersetzungszeit als Text beschreiben, `fixed_string` zusammensetzen],
    [Den Benchmark in der CI laufen lassen, mit Schwelle für Rückschritte], [Rauschen in Messungen, Mediane, Vergleich mit einem Referenzstand],
    table.cell(colspan: 2, text(weight: "bold")[Schwer]),
    [Streams als Argumente], [Kredit in Gegenrichtung, Lebensdauer von Streams auf der Seite des Handlers],
    [Asynchrone Generatoren], [Promise-Typen mit `await_transform`, Coroutinen auf Executoren],
    [Fristen über die Leitung mit `remote.deadline`], [Zeit in verteilten Systemen, Dauer statt Uhrzeit],
    [Ein Fuzzer für die Sitzung: Folgen gültiger Nachrichten über eine Pipe, mit eigenem Mutator], [strukturbewusstes Fuzzing, `LLVMFuzzerCustomMutator`, Zustand über Nachrichten hinweg],
  ),
  caption: [Erweiterungen für den Stand nach 0.4.0, geordnet nach Aufwand.],
)

== Ein Lernpfad

Das Handbuch ist so geordnet, dass es sich von vorn nach hinten lesen lässt. Wer das System erklären können will, kommt mit diesem Weg am schnellsten dorthin:

+ *Überblick verschaffen.* @kap-ueberblick bis #ref(<kap-architektur>, supplement: none) lesen und danach die Tour (`docs/tour/tour.typ`, in VS Code als CodeTour in `.tours/remote.tour`) einmal ganz durchgehen. Ziel: die Schichten und die Objekte aus dem Gedächtnis zeichnen.
+ *Den Weg der Bytes verfolgen.* @kap-protokoll bis #ref(<kap-sitzung>, supplement: none): Nachrichten im Format, Lesen und Schreiben einer Verbindung, die Sitzung, die Aufrufe zuordnet und bedient. Ziel: einen Aufruf vom Packen der Argumente bis zur Antwort erzählen, mit Gegendruck und Abbruch.
+ *Die beiden Enden.* @kap-client und #ref(<kap-server>, supplement: none): die Operation eines Aufrufs, die Gründe, aus denen der Timer eines Aufrufs aufwacht (@tab-timer), Wiederholen und Wiederverbinden, die Handler-Tabelle und das sanfte Stoppen.
+ *Beide Richtungen und Ströme.* @kap-peer und #ref(<kap-streams>, supplement: none): Rückrufe über Peers, Generatoren und Kredit.
+ *Die Querschnitte.* @kap-nebenlaeufigkeit bis #ref(<kap-fehler>, supplement: none): wer welche Daten auf welchem Thread anfasst (@tab-zugriff), wer wen am Leben hält (@abb-zerstoeren), welcher Fehler wann kommt (@tab-fehler).
+ *Nachschlagen und begründen.* @kap-techniken bis #ref(<kap-entscheidungen>, supplement: none) bei Bedarf lesen. Für jede Entscheidung in @kap-entscheidungen eine Alternative nennen und sagen, was sie gekostet hätte.
+ *Prüfen.* Die Verständnisfragen aller Kapitel laut beantworten und erst danach mit @kap-antworten vergleichen, bis keine Antwort mehr nachgeschlagen werden muss.
+ *Bauen.* Eine Erweiterung aus der Tabelle oben umsetzen, mit Test, der ohne die Änderung scheitert. Streams als Argumente oder eine Grenze für eigene Aufrufe berühren fast jedes Kapitel.

#fragen(
  [Wie löst 0.4.0 den Gegendruck, den 0.3.0 als Grenze nannte, warum hält eine Seite, die selbst auf Antworten wartet, das Lesen nicht an, und wie bleiben die Ablehnungen trotzdem begrenzt?],
  [Welche Abwägung steckt in einer Abstraktion des Transports über ein Template oder über Typlöschung, und wie hat `remote` entschieden?],
  [Warum verbindet sich ein Client über TLS nicht von selbst neu, und wie ließe sich das ändern?],
  [Warum kann ein Generator nicht zwischen zwei Elementen warten, und was bietet `remote` stattdessen?],
  [Warum wäre eine Frist, die über die Leitung geht, eine Dauer und keine Uhrzeit?],
)
