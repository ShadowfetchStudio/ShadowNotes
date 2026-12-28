"""Enumerate Mac command surfaces and bind each row to an acceptance exercise.

The named XCTest pair checks related behavior. It does not prove a specific
control works. Exercise that entry point with the positive and negative step
in ManualChecks.md and keep a separate observation against the frozen digest.
"""
import argparse
import csv
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
# Key, scenario, positive and adverse XCTest suffixes.
CHECKS = """
welcome 01 WelcomeFitsInAnInactiveCompactWindowInBothAppearances MinimumAndFullScreenInBothAppearances
sample 01 SampleSetupFindsRenamedNotebookAndAllowsReinstallation InterruptedSampleInstallationCanRetryFromScratch
permanent 09 PermanentDeleteKeepsOriginalSelectionSnapshotUntilFreshConfirmation SelectedDeletionRejectsEntireBatchAfterPeerEditsAndRetrashesAtSameTime
empty 09 EmptyTrashRequiresNewConfirmationAfterSwapAndPreservesLiveSelection EmptyTrashRollsBackAllDeletesOnFailureAndCanRetry
first 01 FirstLaunchOpensEditableNote InterruptedBootstrapRollsBackAndCanRetry
write 01 WriteOrganizeMoveSearchAndReopen FailedFlushKeepsBothScopeAndSelection
capture 02 CaptureFromCompanionAndReturnToBothDrafts PointerQuickCapture
window 03 WindowGeometryAndSidebar CloseSettingsAndDockReopen
focus 03 NoteExpansionWidthAndInlineNoteRenaming MinimumAndFullScreenInBothAppearances
looks 04 PaperInBothAppearances WritingAndOpaqueMediaControlsInBothAppearances
pet 04 PetWindowOptInOpensClosedNoteWithoutTakingFocusOnEnable ReducedMotionIsStationaryAndKeepsTheTargetUnderThePointer
rich 05 RichPlainPasteAndNestedListRoundTripKeepAttachmentIdentity OversizePasteKeepsTheSelectionAndOriginalDocumentEditable
undo 05 NativeUndoTargetsTheActiveBody ResponderChainUndoAndRedoUseThisEditorAndRespectTrash
list 05 TypingAndMarkdownShortcutsProduceBlocks ConsecutiveTypedMarkersDoNotDuplicateListGlyphs
link 05 PasteboardInsertsTextLinkAndNoteReference OnlySafeLinkSchemesSurvive
find 06 WritingMenuAndFindReplace MarkedJapaneseDoesNotEnterAutosaveBeforeCommit
print 06 MultiplePagePDFPreservesFinalPageAndUsesRealText PrintNumbersFollowVisibleIndentLevelsAndMissingAttachmentsStayVisible
export 06 MarkdownExportWritesAttachments FailedBatchExportLeavesNoPartialNotesOrCopiedFiles
reopen 07 FailedLaunchRecoveryCancellationAndExplicitSessionOpen RecoveryReopensCopiedMediaWithoutChangingFailedLibraryOrArchive
paging 12 ShowMoreRefreshesTiesAndDiscardsSupersededResults SearchAndCollectionPagingRetainsSelectionAndResumesLastResult
queue 17 ReviewQueuePrioritizesOlderDecisionsAndPagesTiedHistory Scenario2_ProposedNoteEditedAcceptedAndPersisted
startup 07 V1WithLegacySearchOrder InterruptedUpgradeRollsBackAndCanRetry
draft 08 FlushPersistsTitleAndBody RealSQLiteFullDuringCheckpointRetainsLastAcknowledgedTextAndCanRetry
banner 08 SuccessfulCommitAndConflictCopyRemoveCheckpoints InactiveMessageCannotRunAnOldUndoAndANewFailureSurvives
trash 09 KeyboardTrashConfirmCancelAndRecover DeniedTrashKeepsSelectionAndReportsErrorUntilRetry
history 09 RevisionsAreBoundedAndRestorable RestoreEarlierVersionWaitsForUnsavedChangesInAnotherWindow
backlinks 05 BacklinksUseStructuredLinksOnly FailedFlushKeepsBothScopeAndSelection
recover 09 RecoveryReopensCopiedMediaWithoutChangingFailedLibraryOrArchive RecoveryRejectsOriginalCachesAndAliasesAndPublishesNothingOnFailure
archive 09 BackupCommandCancelAndStorageRecovery BackupDoesNotReplaceAFileSavedByAnotherWriterDuringCollection
restore 09 ReplacingAnEditedBoardPreservesItsConnectedLayoutInAPrivateNotebook FailedBoardReplacementRollsBackTheRecoveryCopyAndLeavesTrashPrivate
check 09 QuickIntegrityCheckPassesHealthyWorkspace CorruptDatabaseReportsClearly
clean 09 PurgeCachesRemovesOpenMaterializedDirectory CollectGarbagePreservesConflictProposalAttachments
drop 10 MediaDragFromCompanionAndKeepEveryCopy DeletedImportDestinationFailsClosedAndReleasesOnlyItsCopy
insert 10 FilePasteRetainsPNGRAWAnd4KMovieOrderAndIdentity PasteMalformedBitmapRespectsNoteAndReportsError
relink 10 MediaLinkMissingOriginalAndRelink IncompatibleRelinkPreservesOriginalMediaKindAndData
memo 11 ShortValidMemoUsesRecorderClockAndRepeatedStartDoesNotOverwrite DeniedAndRestrictedNeverReadAudio
preview 11 MediaPickerAndPreviewWithKeyboard PreviewFailuresDistinguishAnUnavailableLinkFromMalformedData
play 11 MediaPanelMultipleFilesAndInlinePlayback FileThatIsNotReallyMediaIsReportedAsUnplayable
copy 11 DNGImportAndPreviewAfterOriginalIsRemoved SaveCopyCancellationOrChangedSourceKeepsEarlierFileAndCleansStaging
cancel 11 LiveEditorImportAndReopen CancelDuringLargeCopyLeavesNoPartialBatchAndAllowsImmediateRestart
folder 12 PathAndPinnedNavigationDisambiguateDuplicateNames NotebookNestingLimitsAndDeletion
move 12 MovingTheDisplayedSearchResultShowsItsDestinationAndKeepsItSelected MissingMemberRollsBackBatchMove
filter 12 PinnedTagScopeHasStableIdentityAndSurvivesReopen ChangingScopeClearsUnrelatedSearchAndSelection
clone 12 DuplicateCreatesIndependentCopy TrashedItemsRejectStaleWritesAndMoves
submit 13 SearchMatchesAreVisibleInBothLayouts RepeatedReturnWhileSearchingOpensOnceWithoutRestarting
search 13 UnicodeAndWordBoundariesStayWithinVisibleScope RapidSearchDoesNotResurrectAnOlderQueryOrClosedSearch
index 13 RebuildIndex DuplicateTitlesKeepStablePagingAndScopedHitsAfterAnIndexRepair
ocr 13 RecognitionReachesTheRightSourceAndOptOutRemovesOnlyImageText FailedPurgeDoesNotClaimRecognitionWasDisabled
board 14 EveryBoardTemplateAndCompactControls MissingBoardShowsAnError
layout 14 LayoutsPreserveNodesAndSeparateThem NodeSanitizingRejectsNonFiniteGeometry
zoom 14 ViewportIsSavedAndRestored ZoomIsClamped
edge 14 EdgeSelectLabelEditAndChecklistToggle InvalidEdgesAreRejectedNotDropped
canvas 15 BoardWithKeyboardOnly CompetingCardWriteWhileDraggingCannotBeOverwritten
reference 15 CreateNoteFromSelectionAddsReference ReferenceReflectsRenameTrashAndRestoreInOutlineAndAccessibility
render 15 SelectionOnlyExportIsSmaller EmptyAndHugeBoardsExportSafely
consent 16 ConnectedSettingsAndPopulatedInbox MovesNeverExtendNotebookConsentAcrossRestart
token 16 KeychainRoundTripWhenAvailable OldSettingsWindowCannotReactivateRevokedToken
packet 16 SetupSnippetsAreWellFormedAndContextPacketIsExplicit NoteContentCannotGrantPermissions
binary 16 AttachmentsTextBinaryAndMetadataWithoutPaths BinaryRequiresSeparateGrantAndNeverOpensLinkedFiles
listener 16 SocketIsPrivateAndSpeaksLineDelimitedJSON Scenario7_NoListenerByDefaultAndLoopbackOnly
access 16 StatusReportsCapabilitiesWithoutNoteData Scenario1_ReadOnlyScopeCannotBeEscaped
helper 17 CLICommandsAndExitCodes MCPWithoutTokenStillHandshakesAndExplains
proposal 17 Scenario2_ProposedNoteEditedAcceptedAndPersisted RejectedReplayAfterRestartCannotBecomePending
revoke 17 Scenario6_RevokeIsImmediateAndQueuedProposalsRemain RevocationDuringRequestCannotReturnNote
audit 17 ConnectionStateIsDerivedFromRealEvents ActivityLogIsContentFreeAndErrorsNeverLeakSecretsOrPaths
keyboard 18 BoardWithKeyboardOnly BoardCanvasAccessibilityExposesEdgesAndTabExitsAtBounds
attachment 18 MediaPickerAndPreviewWithKeyboard KeyboardAttachmentSelectionSkipsNonFileBlocksAndValidatesSize
ax 19 WritingAndOpaqueMediaControlsInBothAppearances WritingWindowAccessibilityAudit
"""
ROLES = [1,1,2,2,3,3,4,4,4,5,5,6,6,7,7,8,8,9,9,10,10,10]
# Default by enclosing implementation, then prefer the actual command below.
SURFACES = {
    "ShadowNotesApp":"window", "AppModel":"write", "AppServices":"drop",
    "QuickCapture":"capture", "DesktopPet":"pet", "MediaPreview":"preview",
    "MainWindowView":"write", "Theme":"looks", "BoardCanvasView":"canvas",
    "BoardModel":"canvas", "BoardWorkspaceView":"board", "BoardExporter":"render",
    "AttachmentNavigation":"attachment", "NoteEditorView":"rich", "NoteTextView":"rich",
    "NoteEditorModel":"draft", "EmbedViews":"preview", "VoiceRecorder":"memo",
    "AgentInboxView":"proposal", "AgentsSettingsView":"consent", "SettingsView":"window",
    "StorageJob":"archive", "Contract":"access", "main":"helper", "BoardTemplates":"board",
}
TYPES = dict(SidebarView="filter", NotebookRows="folder", NotebookLabel="folder",
             ItemDrop="move", ItemMenu="move", ItemListView="filter", ItemCard="clone", ItemRow="clone",
             MultiSelectionView="move", BannerView="banner", ImportProgressView="cancel",
             WelcomeCard="first", TemplateChooser="board", ShortcutsView="keyboard",
             NoteHeaderView="write", SaveStatusView="draft", NoteInfoView="history", SendToAgentSheet="packet",
             NoteExporter="export", NotePrintRenderer="print", AppearanceSettings="looks", PetSettings="pet",
             PrivacySettings="consent", StorageSettings="archive", PlayerEmbed="play", MissingFileView="relink",
             CodeEmbed="rich", TableCell="rich", TableEmbed="rich", LinkEmbed="link", BoardZoomControls="zoom",
             BoardMinimap="zoom", BoardOutlinePanel="keyboard", TokenSetupView="token", RecoveryView="startup")
CONTROL = re.compile(r"\b(?:Button|Picker|Toggle|Menu|CommandMenu|TextField|TextEditor|SecureField|Slider|Stepper|ColorPicker|DatePicker|Link|ShareLink|NSMenuItem|NSButton|BarButton|NSSavePanel|NSOpenPanel|onTapGesture|onDrop|onDrag|onSubmit|onKeyPress|onExitCommand|onDeleteCommand|onMoveCommand|keyboardShortcut|accessibilityAction|contextMenu|fileImporter|fileExporter|inline|toolbarButton|toolButton|NSAlert|dropDestination|draggable|onContinuousHover)\b(?=\s*[({])")
EVENT = re.compile(r"\bfunc (?:keyDown|mouseDown|mouseDragged|mouseUp|rightMouseDown|scrollWheel|magnify|performDragOperation|performKeyEquivalent|paste|copy|cut|deleteBackward|insertNewline|insertTab|cancelOperation|accessibilityPerform\w+|sn[A-Z]\w+|applicationShouldTerminate|applicationShouldHandleReopen)\b")
RULES = [
    ("restore from|collision|restoresheet","restore"), ("backup|back up|choosebackup|backing up","archive"),
    ("rebuild|index rebuild","index"), ("check database","check"), ("unused storage|clear caches","clean"),
    ("quick capture","capture"), ("desktop pet","pet"), ("trash|delete permanently|restore\\b","trash"),
    ("new board|choose.*template","board"), ("export.*board|boardcommand.export","render"),
    ("expand|collapse|wide page|pagewidth","focus"), ("new window|open in new|sidebar|full screen","window"),
    ("send to an agent|sendtoagent|beginsend","packet"), ("agent suggestions","proposal"),
    ("new notebook|rename notebook|subnotebook|delete notebook","folder"), ("move to|moveselection","move"),
    ("search|query|find across","search"), ("tags?|pinned|pin\\b|favorite|filter|as grid|as list","filter"),
    ("duplicate","clone"), ("find|replace|spell|grammar","find"), ("print","print"),
    ("add files as new|ondrop|dropdestination|dragoperation","drop"), ("link original|relink|convert to copy|original file","relink"),
    ("voice|memo|record","memo"), ("add files|add images|insert media|add media|attach\\.post|media\\.post","insert"),
    ("save a copy|save copy|show in finder|savecopy","copy"), ("next attachment|previous attachment|resizeattachment|attachmentmenu","attachment"),
    ("preview|quick look","preview"), ("pdf…|markdown…|plain text…|export.*note","export"),
    ("checklist|heading|bullet|quote|numbered|divider|list item","list"), ("undo|redo","undo"),
    ("link","link"), ("paste|style|bold|italic|underline|table|strikethrough|highlight|inline code","rich"),
    ("welcome","first"), ("new note|edit title","write"), ("keyboard shortcuts","keyboard"),
]
def key_for(stem, kind, entry):
    default = TYPES.get(kind, SURFACES.get(stem))
    s = entry.lower()
    if kind == "ItemListView" and s.startswith(".ondeletecommand"): return "trash"
    if kind == "WelcomeCard" or "show welcome" in s: return "welcome"
    if "add sample notebook" in s: return "sample"
    if "emptytrash(" in s: return "empty"
    if "permanentdelete(" in s or "deletepermanently(" in s: return "permanent"
    for owner, prefix, key in [
        ("TrashRestoreBar", 'button("restore"', "trash"),
        ("NoteInfoView", 'button("restore"', "history"),
        ("RecoveryView", 'button("open recovered library"', "reopen"),
        ("ItemListView", ".onsubmit { model.opensearchresult()", "submit"),
        ("ItemListView", 'button("show more"', "paging"),
        ("AgentInboxView", 'button("show more suggestions"', "queue"),
    ]:
        if kind == owner and s.startswith(prefix): return key
    if kind == "RecoveryView":
        return "reopen" if s.startswith(('button("show', 'button("quit')) else "recover"
    if kind == "NoteInfoView" and s == "button {": return "backlinks"
    if stem=="Contract" and "attachment" in s and "import_attachment" not in s: return "binary"
    if stem in {"main","Contract"}:
        return "proposal" if re.search("propose|import_attachment|proposal_status", s) else default
    if stem in {"AgentInboxView","AgentsSettingsView"}:
        for words,key in [("pause|revoke|resume|disconnect","revoke"),("keychain|token|rotate","token"),
                          ("log|activity|history","audit"), ("http|port|bridge|listen","listener")]:
            if re.search(words,s): return key
        return default
    if stem == "ShadowNotesApp" and ("boardcommand" in s or 'commandmenu("board")' in s):
        stem, default = "BoardCommand", "board"
    if stem=="ShadowNotesApp" and re.search(r"new note|new notebook",s):
        return "folder" if "notebook" in s else "write"
    if stem.startswith("Board"):
        for words,key in [("export","render"),("align|distribut|arrange|grid|snap|layout","layout"),
                          ("reference|note from|to tasks","reference"),("zoom|actual size|minimap","zoom"),
                          ("connect|arrow|edge","edge"),("outline|accessibility","keyboard"),
                          ("dragoperation|ondrop","drop"),("edit|delete|duplicate|select|resize|keyDown","canvas")]:
            if re.search(words,s,re.I): return key
        return default
    # Match the actual item command before scanning its body and disabled state.
    if kind in {"ItemMenu", "ShadowNotesCommands"}:
        if s.startswith('menu("export")'): return "export"
        if s.startswith('button("duplicate")'): return "clone"
        if s.startswith('button("restore from trash")'): return "trash"
    if stem in {"QuickCapture","DesktopPet","StorageJob"} or kind in {"PetSettings","SendToAgentSheet","TemplateChooser","ImportProgressView","BannerView","AppearanceSettings"}: return default
    if kind=="NoteInfoView" and "version" in s: return "history"
    if stem=="SettingsView" and re.search("image text|vision|ocr|text in images|recogniz",s): return "ocr"
    if kind=="GeneralSettings" and re.search("importmode|when adding|files",s): return "insert"
    if kind=="GeneralSettings" and re.search("capture|shortcut|menu bar",s): return "capture"
    if kind=="StorageSettings" and "restore" in s: return "restore"
    if kind=="StorageSettings" and "collision" in s: return "restore"
    if "boardcommand" in s: return "board"
    if "accessibilityaction" in s: return "ax"
    for words,key in RULES:
        if re.search(words,s): return key
    return default

def entries():
    ui = ROOT / "Sources/ShadowNotesUI"
    sources = list(ui.rglob("*.swift"))
    sources += [ROOT / "Sources" / rel for rel in (
        "ShadowNotesCore/Templates.swift", "ShadowNotesAgentProtocol/Contract.swift", "shadownotes-agent/main.swift")]
    for path in sorted(sources):
        kind = ""
        previous = None
        for line_no,line in enumerate(path.read_text().splitlines(), 1):
            s = line.strip()
            if not s or s.startswith("//"): continue
            decl = re.search(r"\b(?:class|struct|enum|extension)\s+(\w+)", s)
            if decl and not (path.stem == "AppModel" and decl[1] == "PendingOpen"): kind = decl[1]
            stem = path.stem
            if stem == "Templates":
                if kind != "BoardTemplate" or not re.match(r'case \.\w+: return "[^".]+"$', s): continue
                key = "board"
            elif stem == "Contract":
                if not re.match(r'case \w+ = "shadownotes_', s): continue
                key = key_for(stem,kind,s)
            elif stem == "main":
                if not line.startswith('case "') and not re.match(r'case "(?:-|initialize|server/|ping|tools/|resources/|prompts/)', s): continue
                key = "helper"
            elif kind == "BoardCommand" and s.startswith("case .") and "return " in s:
                key = key_for(stem,kind,s)
            elif kind.startswith("Pet") and re.match(r'case \.\w+: "',s):
                key = "pet"
            elif CONTROL.search(s) or EVENT.search(s):
                continuation = s.startswith((".keyboardShortcut", "}.keyboardShortcut", ".accessibilityAction"))
                key = previous if previous and continuation else key_for(stem,kind,s)
            else:
                continue
            if not key: raise ValueError(f"Unmapped file {path}:{line_no}")
            previous = key
            yield key, f"{path.relative_to(ROOT)}:{line_no}", kind, " ".join(s.split())
    # System-provided commands, dynamic responders, and workflows with no
    # dedicated SwiftUI control. Keep a direct implementation anchor.
    for folder,heading,key in (("README.md","## First five minutes","first"),
                               ("README.md","## Build and run","startup"),
                               ("README.md","## Storage and recovery","restore"),
                               ("Docs/AGENTS.md","## ","consent"),
                               ("Docs/CONNECTOR_SPEC.md","## ","helper"),
                               ("Docs/BUILDING.md","# Packaging","startup"),
                               ("Docs/ARCHIVE_FORMAT.md","# Portable backup","archive")):
        for i,title in enumerate((ROOT/folder).read_text().splitlines(),1):
            if title.startswith(heading):
                yield key,f"{folder}:{i}","Guide",title.lstrip("# ")
    for key,rel,needle,label in (
        ("archive","Settings/StorageJob","func backUp(to","Refuse pending imports and protect live data"),
        ("first","AppShell/ShadowNotesApp","AppEnvironment","Open an offline workspace and type"),
        ("startup","AppShell/ShadowNotesApp","AppEnvironment","Reopen an older workspace or retry a failed migration"),
        ("draft","Editor/NoteEditorModel","func flush(","Autosave, quit, reopen and recover"),
        ("keyboard","AppShell/MainWindowView","struct ShortcutsView","Keyboard shortcut reference"),
        ("undo","Editor/NoteTextView","undoManager","Edit > Undo and Redo with two notes"),
        ("rich","Editor/NoteTextView","insertText(","Text services, selection, cut, copy and paste"),
        ("find","Editor/NoteTextView","insertText(","Marked input, graphemes and bidirectional text"),
        ("window","AppShell/ShadowNotesApp","Settings {","Settings, close, Dock reopen and full screen"),
        ("capture","AppShell/QuickCapture","QuickCaptureController","Global shortcut, menu bar and return to caller"),
        ("memo","Editor/VoiceRecorder","VoiceRecorder","Microphone request, interruption and unfinished recording"),
        ("play","Editor/EmbedViews","PlayerViewRepresentable","AVKit play, pause, scrub and volume"),
        ("preview","AppShell/MediaPreview","PreviewPDF","Native PDF page navigation and zoom"),
        ("listener","AppShell/AppServices","startHTTP","Optional loopback transport"),
        ("ax","AppShell/AppServices","announce(message","Spoken notices and error announcements"),
    ):
        p = ui / (rel + ".swift")
        i = next(i for i,x in enumerate(p.read_text().splitlines(),1) if needle in x)
        yield key, f"{p.relative_to(ROOT)}:{i}", p.stem, label


def generate(path):
    tests = {}
    for folder in ("Tests","UITests"):
        for p in (ROOT / folder).rglob("*.swift"):
            for name in re.findall(r"\bfunc (test\w+)\(",p.read_text()):
                tests.setdefault(name,[]).append(p.relative_to(ROOT))
    pairs = {}
    for row in CHECKS.strip().splitlines():
        key,num,positive,adverse = row.split()
        pairs[key] = (num, "test"+positive, "test"+adverse)
    rows = []
    for key,source,owner,label in entries():
        number,positive,adverse = pairs[key]
        for name in (positive,adverse):
            if len(tests.get(name,[])) != 1:
                raise ValueError(f"Missing or ambiguous test {name} for {key}")
        rows.append([f"T{number}",ROLES[int(number)-1],key,label,owner,source,positive,adverse,"Pending direct observation"])
    with path.open("w",encoding="utf-8",newline="") as stream:
        writer = csv.writer(stream,delimiter="\t",lineterminator="\n")
        writer.writerow(["Case","Reviewer","Exercise","Entry point","Owner","Implementation","Success check","Adverse or boundary check","Status"])
        writer.writerows(rows)
    print(f"{len(rows)} command and entry records. Multiple routes can lead to the same action.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    generate(parser.parse_args().output)
