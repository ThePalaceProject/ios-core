# UI journey fixtures

Served in-process by the DEBUG mock backend; see
[`docs/Testing/UI_JOURNEYS.md`](../../docs/Testing/UI_JOURNEYS.md).

All fixtures here were written for this repository and use the reserved host
`palace-fixtures.test`. They contain no patron data and no licensed content.

`quiet-harbors.epub` (*A Field Guide to Quiet Harbors*, "June Calloway") is
an EPUB 3 with three chapters of original text and a Notes document, written
for these tests. It is dedicated to the public domain under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/), as its
`dc:rights` also states. The author name is fictional. Chapter Three has one
footnote: a `doc-noteref` reference whose number is in a `<sup>` element, an
`aside` with `doc-footnote`, and a `doc-backlink` link back. The markup follows
the DAISY reading-420 test, which the VoiceOver speech tests reproduce. Chapter
Two has one endnote: its `noteref` links to an `endnote` list item in
`notes.xhtml`, the last spine item, which links back with a `doc-backlink`.
Chapter Two also has a second endnote with no way back: its `noteref` has
no `id`, and its note in `notes.xhtml` has no `doc-backlink`.

*Still Water* is a bearer-token audiobook manifest with one track, also
written for these tests. `still_water_track.m4a` is that track: ten minutes of
generated silence (AAC, 8 kHz mono), with no recorded or licensed content.
Only `journey_audiobook_playback` serves it; the mock backend answers the
byte ranges AVFoundation asks for. `journey_audiobook_close_mid_load` serves
no track, so its player ends in an error alert.
