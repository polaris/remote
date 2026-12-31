// Layout and helpers shared by the handbook and the code tour.
//
// Both documents read the sources of the repository, so they must be compiled with the
// repository as root:
//     typst compile --root . docs/handbuch/handbuch.typ
//     typst compile --root . docs/tour/tour.typ

#import "@preview/fletcher:0.5.8" as fletcher: diagram, node, edge
#import "@preview/cetz:0.4.2"

// One colour per part of the system, used in all diagrams.
#let farbe = (
  api: rgb("#6b46c1"),        // procedure, invocation: the typed API
  client: rgb("#2b6cb0"),     // client, client_impl
  server: rgb("#2f855a"),     // server, server_impl
  sitzung: rgb("#2c7a7b"),    // session, peer, context: one connection seen from one end
  stream: rgb("#b83280"),     // stream, generator, credit
  transport: rgb("#c05621"),  // connection, sockets, bytes
  protokoll: rgb("#975a16"),  // msgpack-rpc messages
  fehler: rgb("#c53030"),     // errors
  nutzer: rgb("#4a5568"),     // user code: handlers, callers
  akzent: rgb("#1a365d"),     // headings
  hinter: rgb("#f4f6f8"),     // background of code and boxes
)

// Light fill for diagram nodes.
#let hell(c) = c.lighten(85%)

#let schrift-titel = ("Source Sans 3", "Source Sans Pro")
#let schrift-code = "DejaVu Sans Mono"

#let dokument(titel: "", untertitel: "", autor: "", datum: "", stand: "", body) = {
  set document(title: titel, author: autor)
  set text(font: "Libertinus Serif", size: 11pt, lang: "de", region: "DE")
  set par(justify: true, leading: 0.62em, spacing: 1.0em)
  set heading(numbering: "1.1")
  // References to chapters read "Kapitel 3", to sections "Abschnitt 3.2".
  show heading.where(level: 1): set heading(supplement: [Kapitel])

  show heading: set text(font: schrift-titel, fill: farbe.akzent, weight: "semibold")
  show heading.where(level: 1): it => {
    pagebreak(weak: true)
    v(1.5cm)
    if it.numbering != none {
      text(size: 13pt, fill: farbe.akzent.lighten(30%))[Kapitel #counter(heading).display()]
      v(0.2cm)
    }
    text(size: 24pt, it.body)
    v(0.8cm)
  }
  show heading.where(level: 2): set text(size: 14pt)
  show heading.where(level: 2): set block(above: 1.6em, below: 0.8em)
  show heading.where(level: 3): set text(size: 11.5pt)

  // Inline code scales with the text around it, so that it also fits small diagram labels.
  show raw: set text(font: schrift-code)
  show raw.where(block: false): set text(size: 0.84em)
  show raw.where(block: true): set text(size: 8.3pt)
  show raw.where(block: true): block.with(fill: farbe.hinter, inset: 8pt, radius: 3pt, width: 100%)

  set table(stroke: 0.5pt + luma(190), inset: (x: 6pt, y: 5pt), align: left)
  show table: set par(justify: false)
  show table: set text(size: 9.5pt)
  show table.cell.where(y: 0): set text(weight: "bold")
  show figure.caption: set text(size: 9.5pt)
  show figure: set block(breakable: false)
  show figure: set par(justify: false)
  show link: set text(fill: farbe.client)

  // Title page.
  set page(paper: "a4", margin: (x: 2.3cm, y: 2.6cm))
  align(center + horizon)[
    #text(font: schrift-titel, size: 34pt, fill: farbe.akzent, weight: "semibold", titel)
    #v(0.4cm)
    #text(font: schrift-titel, size: 15pt, fill: farbe.akzent.lighten(25%), untertitel)
    #v(2cm)
    #text(size: 12pt)[#autor \ #datum]
    #if stand != "" {
      v(0.4cm)
      text(size: 10pt, fill: luma(90), stand)
    }
  ]
  pagebreak()

  set page(
    numbering: "1",
    header: context {
      let here-page = here().page()
      let starts = query(heading.where(level: 1)).filter(h => h.location().page() == here-page)
      if starts.len() == 0 {
        let before = query(heading.where(level: 1).before(here()))
        if before.len() > 0 {
          set text(size: 9pt, fill: luma(110), font: schrift-titel)
          [#titel #h(1fr) #before.last().body]
          v(-0.5em)
          line(length: 100%, stroke: 0.4pt + luma(190))
        }
      }
    },
  )
  counter(page).update(1)
  outline(title: [Inhalt], depth: 2, indent: auto)
  body
}

// ---------------------------------------------------------------------------------------------
// Boxes.

// Key point, highlighted.
#let merke(body) = block(
  fill: rgb("#ebf4ff"),
  stroke: (left: 3pt + farbe.client),
  inset: (x: 10pt, y: 8pt),
  width: 100%,
  breakable: false,
)[*Merke:* #body]

// A trap: something that is easy to get wrong.
#let vorsicht(body) = block(
  fill: rgb("#fff5f5"),
  stroke: (left: 3pt + farbe.fehler),
  inset: (x: 10pt, y: 8pt),
  width: 100%,
  breakable: false,
)[*Vorsicht:* #body]

// What to say when someone asks: a short, quotable explanation.
#let erklaeren(body) = block(
  fill: rgb("#f0fff4"),
  stroke: (left: 3pt + farbe.server),
  inset: (x: 10pt, y: 8pt),
  width: 100%,
  breakable: false,
)[*Zum Erklären:* #body]

// A design decision with its reasons.
#let entscheidung(titel, lage: [], optionen: [], wahl: [], beleg: []) = block(
  stroke: 0.6pt + farbe.akzent.lighten(40%),
  radius: 3pt,
  inset: 9pt,
  width: 100%,
  breakable: false,
)[
  #text(font: schrift-titel, weight: "semibold", fill: farbe.akzent)[Entscheidung: #titel]
  #set text(size: 10pt)
  #grid(
    columns: (2.6cm, 1fr),
    row-gutter: 0.55em,
    column-gutter: 0.6em,
    [*Ausgangslage*], lage,
    [*Möglichkeiten*], optionen,
    [*Wahl*], wahl,
    [*Beleg*], beleg,
  )
]

// Questions at the end of a chapter, with a pointer to the answers
// (section <antworten-N> in the chapter with the answers).
#let fragen(..items) = {
  heading(level: 2, numbering: none, outlined: false)[Verständnisfragen]
  enum(..items)
  context {
    let ziel = label("antworten-" + str(counter(heading).get().first()))
    if query(ziel).len() > 0 {
      block(above: 0.8em, text(size: 9pt, fill: luma(80))[Antworten in #ref(ziel).])
    }
  }
}

// An answer in the chapter with the answers: the question in bold, kept on the page together
// with the start of its answer.
#let fa(nr, frage, antwort) = {
  block(above: 1.3em, below: 0.55em, sticky: true,
    text(weight: "bold")[#numbering("1.", nr) #frage])
  antwort
}

// Small label inside diagrams.
#let klein(body) = text(size: 8pt, body)

// ---------------------------------------------------------------------------------------------
// Source code.
//
// Excerpts are found by an anchor, a piece of text on their first line, instead of by line
// numbers. They follow the code when it moves, and an anchor that no longer exists stops the
// build instead of showing the wrong lines.

#let _zeilen(pfad) = read("/" + pfad).split("\n")

// Index (0-based) of the first line at or after `ab` that contains `anker`.
#let _finde(zeilen, anker, pfad, ab: 0) = {
  let i = zeilen.slice(ab).position(z => z.contains(anker))
  if i == none { panic("Anker nicht gefunden in " + pfad + ": " + anker) }
  ab + i
}

// Leading whitespace of a line.
#let _einzug(zeile) = {
  let m = zeile.match(regex("^\s*"))
  if m == none { "" } else { m.text }
}

// Index of the line that closes the block opened on line `start`: the first later line that
// begins with a closing brace at the same indentation.
#let _ende(zeilen, start, pfad) = {
  let einzug = _einzug(zeilen.at(start))
  let i = zeilen.slice(start + 1).position(z => z.starts-with(einzug + "}"))
  if i == none { panic("Kein Blockende gefunden in " + pfad + " nach Zeile " + str(start + 1)) }
  start + 1 + i
}

// "file:line" of the first line that contains `anker`, for references in the text.
#let ort(pfad, anker) = {
  let zeilen = _zeilen(pfad)
  let n = _finde(zeilen, anker, pfad) + 1
  let datei = pfad.split("/").last()
  raw(datei + ":" + str(n))
}

// Line number of the first line that contains `anker`.
#let zeile(pfad, anker) = _finde(_zeilen(pfad), anker, pfad) + 1

// An excerpt of a source file with its real line numbers.
//
// von:      anchor of the first line.
// bis:      anchor of the last line (searched after the first); none for the end of the block
//           that the first line opens, as determined by the indentation of its closing brace.
// zeilen:   number of lines instead of bis.
// davor:    lines to include before the anchor, such as a doc comment.
// markiert: anchors of lines to highlight.
// titel:    caption above the excerpt; auto for "file, lines a–b".
#let auszug(pfad, von, bis: none, zeilen: none, davor: 0, markiert: (), titel: auto, sprache: "cpp") = {
  let alle = _zeilen(pfad)
  let anfang = _finde(alle, von, pfad)
  let ende = if zeilen != none { anfang + zeilen - 1 } else if bis != none {
    _finde(alle, bis, pfad, ab: anfang)
  } else { _ende(alle, anfang, pfad) }
  let anfang = calc.max(0, anfang - davor)
  let stueck = alle.slice(anfang, ende + 1)
  let kopf = if titel == auto {
    [#raw(pfad), Zeilen #(anfang + 1)–#(ende + 1)]
  } else { titel }
  // Short excerpts stay on one page; long ones may break.
  block(width: 100%, breakable: stueck.len() > 30, above: 0.9em, below: 0.9em, {
    block(below: 3pt, sticky: true, text(size: 8.5pt, fill: luma(90), font: schrift-titel, kopf))
    show raw.line: it => {
      let nr = it.number + anfang
      let hervor = markiert.any(m => it.text.contains(m))
      // A grid keeps wrapped continuation lines in the code column, clear of the numbers.
      let inhalt = grid(
        columns: (2.4em, 1fr),
        column-gutter: 0.9em,
        align(right, text(fill: luma(140), str(nr))), it.body,
      )
      block(
        width: 100%, above: 0pt, below: 0pt, outset: (y: 1.5pt),
        fill: if hervor { rgb("#fff3c4") } else { none },
        inhalt,
      )
    }
    raw(block: true, lang: sprache, stueck.join("\n"))
  })
}

// ---------------------------------------------------------------------------------------------
// Diagrams.

// msgpack bytes with their meaning: felder is a list of (hex, label, colour).
#let bytes(..felder) = {
  set text(size: 8pt)
  grid(
    columns: felder.pos().len(),
    column-gutter: 3pt,
    ..felder.pos().map(f => block(
      fill: hell(f.at(2, default: farbe.protokoll)),
      stroke: 0.5pt + f.at(2, default: farbe.protokoll),
      inset: (x: 5pt, y: 4pt),
      radius: 2pt,
      align(center)[#text(font: schrift-code, weight: "bold", f.at(0)) \ #text(fill: luma(60), f.at(1))],
    )),
  )
}

// A sequence diagram.
//
// spalten:  list of (name, colour).
// schritte: list of (from, to, label) or (from, to, label, colour); from == to draws a note
//           on that lifeline. Columns are numbered from 0. A step (none, none, label) is a
//           separator across the whole diagram.
#let sequenz(spalten, schritte, breite: 3.0, abstand: 0.72) = cetz.canvas(length: 1cm, {
  import cetz.draw: *
  let n = spalten.len()
  let unten = -(schritte.len() + 0.6) * abstand
  for (i, s) in spalten.enumerate() {
    let x = i * breite
    line((x, 0), (x, unten), stroke: (paint: luma(160), dash: "dashed", thickness: 0.5pt))
    content((x, 0.32), box(fill: hell(s.at(1)), stroke: 0.6pt + s.at(1), inset: 4pt, radius: 2pt,
      text(size: 8pt, weight: "bold", s.at(0))))
  }
  for (j, m) in schritte.enumerate() {
    let y = -(j + 1) * abstand
    let a = m.at(0)
    let b = m.at(1)
    let label = m.at(2)
    let c = m.at(3, default: black)
    if a == none {
      line((-0.4, y), ((n - 1) * breite + 0.4, y), stroke: (paint: luma(180), thickness: 0.4pt))
      content(((n - 1) * breite / 2, y), box(fill: white, inset: 2pt, text(size: 7.5pt, style: "italic", fill: luma(80), label)))
    } else if a == b {
      rect((a * breite - 0.08, y - 0.2), (a * breite + 0.08, y + 0.2), fill: hell(c), stroke: 0.5pt + c)
      content((a * breite + 0.2, y), anchor: "west", text(size: 7.5pt, fill: c.darken(20%), label))
    } else {
      line((a * breite, y), (b * breite, y), mark: (end: ">", fill: c), stroke: 0.7pt + c)
      content(((a + b) / 2 * breite, y + 0.04), anchor: "south", text(size: 7.5pt, label))
    }
  }
})
