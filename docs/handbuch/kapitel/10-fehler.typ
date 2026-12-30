#import "../../vorlage.typ": *

= Fehler <kap-fehler>

Ein entfernter Aufruf kann auf mehr Arten scheitern als ein lokaler: Die Verbindung fehlt oder bricht ab, die Gegenstelle schickt Unsinn, der Server kennt die Prozedur nicht, der Handler wirft, die Antwort kommt nicht rechtzeitig. `remote` meldet all das auf eine einheitliche Weise: als `boost::system::system_error` mit einem Fehlercode. Dieses Kapitel zeigt die Codes, wo jeder entsteht und wie er zum Aufrufer gelangt.

== Die Fehlercodes

#auszug("include/remote/error.h", "/// Errors reported by remote.", bis: "struct boost::system::is_error_code_enum<remote::error> : std::true_type {};")

Drei Teile machen aus der Aufzählung einen vollwertigen Fehlercode von `boost::system`:

- *Eine `error_category`*, die den Codes einen Namen („remote“) und Texte gibt. Sie ist ein statisches Objekt in einer Funktion, deren erste Ausführung C++ threadsicher initialisiert:
  #auszug("src/error.cpp", "const boost::system::error_category &error_category() noexcept {")
- *`make_error_code(error)`* im Namensraum `remote`. `boost::system` findet die Funktion über argumentabhängige Suche (ADL), wenn es einen `remote::error` in einen `error_code` umwandeln soll.
- *Die Spezialisierung `is_error_code_enum<remote::error>`.* Sie erlaubt die implizite Umwandlung. Erst dadurch übersetzen `throw system_error{error::timed_out}` und `ec == remote::error::timed_out`.

Die Zahlenwerte 4, 5 und 6 gehören zum Format auf der Leitung (@kap-protokoll-fehler). Die anderen sind frei, sollten sich aber auch nicht ändern, weil Nutzer sie speichern oder vergleichen könnten.

== Wo welcher Fehler entsteht

#figure(
  table(
    columns: (auto, 1fr, 1fr),
    table.header[Code][Entsteht][Wer ihn sieht],
    [`not_connected`], [`transact`: kein `connection_` oder Verbindung geschlossen], [ein Aufruf],
    [`msgid_in_use`], [`transact`: ID schon in der Tabelle], [ein Aufruf],
    [`timed_out`], [`transact`: Timer abgelaufen, keine Antwort], [ein Aufruf],
    [`operation_aborted`], [`transact`: Abbruch durch den Aufrufer; oder Leseschleife beendet durch `close()`], [ein Aufruf bzw. alle auf der Verbindung],
    [`protocol_error`], [`receive()` (kaputtes msgpack) oder `parse_message` (kein msgpack-rpc)], [Client: alle Aufrufe der Verbindung; Server: niemand, Verbindung zu],
    [`message_too_large`], [`receive()`: eine Grenze verletzt], [Client: alle Aufrufe der Verbindung; Server: niemand, Verbindung zu],
    [`unknown_procedure`], [Server, `handle_request`], [ein Aufruf, über die Leitung],
    [`invalid_arguments`], [Server, `convert_arguments`], [ein Aufruf, über die Leitung],
    [`procedure_failed`], [Server: der Handler warf; Client: fremdes Fehlerobjekt], [ein Aufruf, über die Leitung],
    [`invalid_result`], [Client, `call<Result>`: `as<Result>()` scheitert], [ein Aufruf],
    [`eof`, `connection_reset` …], [Transport, in `receive()` oder beim Verbinden], [alle Aufrufe der Verbindung],
  ),
  caption: [Alle Fehler, die ein Aufrufer sehen kann.],
) <tab-fehler>

#figure(
  diagram(
    spacing: (7mm, 6mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[Handler wirft \ #klein[Server]], name: <h>, fill: hell(farbe.nutzer), width: 28mm),
    node((0, 1), align(center)[Argumente passen nicht \ #klein[Server]], name: <a>, fill: hell(farbe.server), width: 28mm),
    node((0, 2), align(center)[Name unbekannt \ #klein[Server]], name: <n>, fill: hell(farbe.server), width: 28mm),
    node((1.4, 1), align(center)[`pack_error` \ #klein[`[code, message]`]], name: <pe>, fill: hell(farbe.protokoll), width: 26mm),
    node((3.1, 1), align(center)[`make_exception` \ #klein[Client]], name: <me>, fill: hell(farbe.protokoll), width: 26mm),
    node((2.8, 3), align(center)[`receive()`, Transport \ #klein[Verbindung endet]], name: <rx>, fill: hell(farbe.transport), width: 30mm),
    node((2.8, -1), align(center)[`transact` \ #klein[`timed_out`, `not_connected`, \ `msgid_in_use`, Abbruch]], name: <tr>, fill: hell(farbe.client), width: 32mm),
    node((4.3, 2), align(center)[`fail_pending_calls`], name: <fp>, fill: hell(farbe.client), width: 30mm),
    node((5.6, 0.5), align(center)[`system_error` \ im `exception_ptr`], name: <se>, fill: hell(farbe.fehler), width: 28mm),
    node((5.6, 2.2), align(center)[`call<Result>` \ #klein[`invalid_result`]], name: <ir>, fill: hell(farbe.client), width: 28mm),
    node((7, 1.3), align(center)[*Aufrufer*], name: <c>, fill: hell(farbe.nutzer), width: 20mm),
    edge(<h>, <pe>, "-|>"), edge(<a>, <pe>, "-|>"), edge(<n>, <pe>, "-|>"),
    edge(<pe>, <me>, "-|>", klein[Leitung], label-side: left),
    edge(<me>, <se>, "-|>"),
    edge(<tr>, <se>, "-|>"),
    edge(<rx>, <fp>, "-|>"),
    edge(<fp>, <se>, "-|>"),
    edge(<ir>, <se>, "-|>"),
    edge(<se>, <c>, "-|>"),
  ),
  caption: [Woher Fehler kommen und wie sie den Aufrufer erreichen.],
) <abb-fehlerfluss>

== Wie ein Fehler beim Aufrufer ankommt

Alle Fehler eines Aufrufs werden in der Coroutine `call<Result>` oder in `transact` als `system_error` geworfen. `co_spawn` fängt die Ausnahme und übergibt sie als `std::exception_ptr` an das Token. Was der Aufrufer sieht, hängt vom Token ab:

- *`use_awaitable` oder `deferred` in einer Coroutine:* Die Ausnahme wird beim `co_await` erneut geworfen.
- *`use_future`:* `get()` wirft sie.
- *Callback:* Er bekommt den `exception_ptr` als erstes Argument und entscheidet selbst, ob er ihn mit `std::rethrow_exception` auspackt.

```cpp
try {
    co_await client.async_call(add(1, 2));
} catch (const boost::system::system_error &e) {
    if (e.code() == remote::error::unknown_procedure) { /* … */ }
    std::cerr << e.what() << '\n';   // enthält die Meldung des Servers
}
```

#entscheidung(
  [Fehler als `exception_ptr` mit `system_error`],
  lage: [Asio meldet Fehler üblicherweise als `error_code`. Ein Fehler vom Server bringt aber eine Meldung mit, etwa den Text einer Ausnahme im Handler, und die soll beim Aufrufer ankommen.],
  optionen: [(a) Signatur `void(error_code, T)`; die Meldung ginge verloren. (b) Eine eigene Hierarchie von Ausnahmeklassen. (c) Signatur `void(exception_ptr, T)` mit einer `system_error`, die Code und Meldung trägt.],
  wahl: [(c). Sie ergibt sich auch von selbst aus `co_spawn` mit einer Coroutine. Der Nutzer prüft den Code mit `==` gegen `remote::error` oder `boost::asio::error`, und `what()` enthält die Meldung des Servers.],
  beleg: [Test „exceptions thrown by handlers are reported with their message“.],
)

== Fehler, die ganze Verbindungen betreffen

Manche Fehler gehören zu keinem einzelnen Aufruf: Die Verbindung bricht ab, die Gegenstelle schickt Unsinn, eine Antwort ist zu groß. Auf dem Client beendet jeder davon die Leseschleife, und `fail_pending_calls` gibt den Grund an *alle* Aufrufe weiter, die auf dieser Verbindung warten. Danach ist der Client nicht mehr verbunden; der nächste Aufruf scheitert mit `not_connected`, bis der Nutzer neu verbindet.

Auf dem Server gibt es niemanden, dem man einen solchen Fehler melden könnte: Ohne gültige Nachricht gibt es keine msgid. Der Server schließt die Verbindung, und der Client sieht einen Transportfehler. Nur diese eine Verbindung ist betroffen; alle anderen laufen weiter (Test „malformed input closes only the offending connection“).

== Fehler beim Einrichten

Fehler, die ein Programmierfehler sind und nicht von der Gegenstelle kommen, meldet `remote` sofort und synchron als `std::logic_error`:

- `add_procedure` für einen Namen, der schon registriert ist.
- `add_procedure` nach `start()`.
- ein zweites `start()`.

Fehler beim Binden, etwa ein belegter Port, kommen als `system_error` aus dem Konstruktor des `server`. Fehler beim Verbinden kommen aus `async_connect` wie jeder andere asynchrone Fehler.

== Stille Fehler

Zwei Stellen verschlucken Fehler absichtlich:

- *Benachrichtigungen.* `notify` meldet keine Fehler, und der Server verwirft Fehler beim Ausführen einer Benachrichtigung. So sieht es msgpack-rpc vor: Eine Benachrichtigung hat keine Antwort, also auch keine Fehlerantwort.
- *Destruktoren.* `~client` und `~server` fangen alles, was `close()` oder `stop()` werfen könnten. Ein Destruktor darf nicht werfen. In der Praxis werfen beide nur, wenn sie keine Arbeit mehr einreihen können, etwa bei Speichermangel; dann schließt der `io_context` die Verbindungen, wenn er stirbt.

Jede dieser Stellen trägt einen Kommentar `NOLINT(bugprone-empty-catch)` mit Begründung, damit clang-tidy sie nicht als vergessene Fehlerbehandlung meldet.

#fragen(
  [Welche drei Teile machen `remote::error` zu einem Fehlercode von `boost::system`?],
  [Welche Fehler betreffen einen einzelnen Aufruf, welche alle Aufrufe einer Verbindung?],
  [Warum kann der Server einen Formatfehler nicht melden, und was sieht der Client stattdessen?],
  [Wie kommt der Text einer Ausnahme aus einem Handler beim Aufrufer an?],
  [Warum wirft `add_procedure` eine `std::logic_error` und keine `system_error`?],
  [Wo verschluckt `remote` Fehler absichtlich, und warum?],
)
