//
//  SpokenText.swift
//  PalaceUITests
//
//  What VoiceOver is expected to say, in one place, so a label change is a
//  one-line update here. Values are the full utterance XCUIVoiceOverService
//  reports on iOS 27: label, value, traits and hint, separated by spaces.
//  Recorded against the fixture library in English.
//

enum SpokenText {

    enum TabBar {
        static let selectedCatalog = "Tab Bar selected Catalog Tab 1 of 4"
        static let selectedMyBooks = "selected My Books Tab 2 of 4"
        static let selectedSettings = "selected Settings Tab 4 of 4"
    }

    enum Settings {
        static let heading = "Palace Settings Heading"
        static let libraries = "Libraries. Add, remove, or configure libraries Button"
        static let wifiOnlySwitchOff = "Download Only on Wi-Fi Switch button off Double tap to toggle setting."
        static let aboutApp = "About App Button"
        static let skipForward30 = "Skip Forward , 30 seconds Button Pop up button Double tap to activate the picker"
        static let skipBack30 = "Skip Back , 30 seconds Button Pop up button Double tap to activate the picker"
    }

    enum AddLibrary {
        static let heading = "Add Library Heading"
        static let closeButton = "Close Button"
    }

    enum SignIn {
        static let heading = "Account Heading"
        static let libraryName = "Fixture Public Library"
        static let barcodeField = "Barcode Barcode Text field Double tap to edit."
        static let pinField = "PIN PIN Secure text field Double tap to edit."
        static let showPIN = "Show Button"
        static let signInDimmed = "Sign in dimmed Button"
    }

    /// The fixture book as a row in a book list.
    static let fixtureBookRow =
        "A Field Guide to Quiet Harbors, by June Calloway Button Opens book details Actions available"

    enum Catalog {
        static let search = "Search Catalog Button"
        static let bookList = "Books list 1 book \(SpokenText.fixtureBookRow)"
    }

    enum BookDetail {
        static let title = "A Field Guide to Quiet Harbors Heading"
        static let author = "June Calloway"
        static let borrow = "Borrow Button"
        static let descriptionHeading = "DESCRIPTION Heading"
        static let informationHeading = "INFORMATION Heading"
        static let format = "FORMAT , ePub"
        /// Start of the description's expand button, offered only when the text
        /// runs past its collapsed height. The fixture's description is short.
        static let more = "More"
        /// Start of the help button in the bar above the page.
        static let help = "Get Help"
    }

    /// The loan sheet that opens after Borrow.
    enum BorrowSheet {
        static let borrowed = "Borrowed A Field Guide to Quiet Harbors."
        static let downloadStarted = "Download started for A Field Guide to Quiet Harbors."
        static let downloadCompleted = "Download completed for A Field Guide to Quiet Harbors."
        static let read = "Read Button"
    }

    /// The sheet that opens from Return on a borrowed book's detail page.
    enum ReturnSheet {
        static let title = "A Field Guide to Quiet Harbors"
        static let author = "June Calloway"
        static let returnLoan = "Return Loan Button"
    }

    enum MyBooks {
        static let search = "Search Books Button"
        static let sort = "Sort by Title Button"
        /// Names spoken by a swipe down on a borrowed book's row (Actions rotor).
        static let readAction = "Read"
        static let returnAction = "Return"
    }

    /// The footnote in Chapter Three of the fixture EPUB, marked up like the
    /// DAISY reading-420 test.
    enum Footnote {
        static let referenceLabel = "Footnote 1"
        /// The hidden label the reader puts first in a note when a link lands on it.
        static let noteArrival = "Footnote"
        /// The reader's label for the note's doc-backlink link.
        static let backlinkLabel = "Back to reference"
        static let noteTextStart = "1 The grooves are deepest"
    }

    /// The endnote in Chapter Two of the fixture EPUB: the reference links to a
    /// note in a separate Notes document. The reader labels references and
    /// notes the same way for footnotes and endnotes.
    enum Endnote {
        static let referenceLabel = "Footnote 1"
        /// The hint VoiceOver adds on its first stop in a newly loaded chapter
        /// document, where the reader offers the Blocks rotor.
        static let newDocumentHint = "Use the rotor to access Blocks"
        static let noteArrival = "Footnote \(newDocumentHint)"
        static let noteTextStart = "The lens was ground by hand"
        static let backlinkLabel = "Back to reference"
    }

    /// The endnote in Chapter One of the fixture EPUB: the reference has no id
    /// and the note has no backlink, so the reader adds its own way back.
    enum EndnoteWithoutBacklink {
        static let referenceLabel = "Footnote 2"
        static let noteArrival = Endnote.noteArrival
        static let noteTextStart = "The stones were laid without mortar"
        /// The reader's link at the end of a note that has no backlink.
        static let returnLinkLabel = "Back to text"
        /// What the reader announces once the link has returned focus.
        static let returnAnnouncement = "Back to text"
    }

    enum AudiobookPlayer {
        static let seekBarLabel = "Playback position"
        /// The seek bar's utterance starts with its label; the value follows.
        static let seekBarPrefix = "Playback position "
        static let pauseLabel = "Pause"
        static let playLabel = "Play"
    }
}
