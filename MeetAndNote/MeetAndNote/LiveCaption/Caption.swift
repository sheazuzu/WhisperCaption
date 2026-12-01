import Foundation
import SwiftUI

/// Models for live captions. A `Caption` is a single bubble in the UI: text +
/// source (mic / system) + detected language + finality. Streaming updates
/// re-emit the same id with new text until it's finalized.

nonisolated enum CaptionSource: String, Sendable, Hashable, Codable {
    case microphone
    case system
}

/// Languages supported across the engine surface. The case set covers the
/// union of WhisperKit (≈99), ElevenLabs Scribe v2 (≈99), and Deepgram
/// Nova-3 (≈34) documented support. Raw value is ISO 639-1 wherever a
/// 1-letter code exists; one exception (`jw`) follows Whisper's tokenizer
/// table, which uses the legacy `jw` rather than the modern `jv`.
///
/// `iso639_3` is provided for cloud engines (ElevenLabs Scribe v2) that
/// take 3-letter codes. `displayName` is shown in the picker.
///
/// Engines declare which of these they accept via their static
/// `supportedLanguages` — the Speech Recognition section surfaces a
/// warning chip when the user's selection contains entries the active
/// engine can't honour.
nonisolated enum Language: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case af, am, ar
    case `as` = "as"
    case az
    case ba, be, bg, bn, bo, br, bs
    case ca, cs, cy
    case da, de
    case el, en, es, et, eu
    case fa, fi, fo, fr
    case gl, gu
    case ha, he, hi, hr, ht, hu, hy
    case id
    case `is` = "is"
    case it
    case ja
    case jw         // Whisper's legacy code for Javanese (ISO 639-3 "jav")
    case ka, kk, km, kn, ko
    case la, lb, ln, lo, lt, lv
    case mg, mi, mk, ml, mn, mr, ms, mt, my
    case ne, nl, nn, no
    case oc
    case pa, pl, ps, pt
    case ro, ru
    case sa, sd, si, sk, sl, sn, so, sq, sr, su, sv, sw
    case ta, te, tg, th, tk, tl, tr, tt
    case uk, ur, uz
    case vi
    case yi, yo
    case zh

    var id: String { rawValue }

    /// Human-friendly label, used in pickers and chips.
    var displayName: String { Self.metadata[self]?.name ?? rawValue.uppercased() }

    /// ISO 639-3 three-letter code, used by ElevenLabs Scribe v2 for the
    /// `language_code` parameter. Falls back to the 2-letter raw value if
    /// a 3-letter mapping isn't registered (won't happen in practice — the
    /// metadata table covers every case).
    var iso639_3: String { Self.metadata[self]?.iso3 ?? rawValue }

    /// 2-letter code used by Whisper (`DecodingOptions.language`) and
    /// Deepgram. Matches the raw value, which equals Whisper's tokenizer
    /// entry (including the legacy `jw` for Javanese).
    var whisperCode: String { rawValue }

    /// BCP-47 identifier for `Locale.Language(identifier:)`, used by the
    /// Apple Translation framework. We hand it the 2-letter code, with one
    /// remap: Whisper's `jw` becomes BCP-47 `jv` (the modern tag Apple
    /// expects). Apple Translation supports far fewer languages than Whisper
    /// transcribes — un-mappable pairs fail at session-open time and surface
    /// in `CaptionTranslator.permanentlyFailed`.
    var bcp47: String {
        switch self {
        case .jw: return "jv"
        default:  return rawValue
        }
    }

    /// Short uppercase badge text for compact UI chips.
    var badge: String { rawValue.uppercased() }

    /// Single source of truth for English name + ISO 639-3 code, keyed by
    /// case. A flat table beats a 200-arm switch — and adding a language
    /// is one row, not five edits in five different methods.
    private static let metadata: [Self: (name: String, iso3: String)] = [
        .af: ("Afrikaans", "afr"),
        .am: ("Amharic", "amh"),
        .ar: ("Arabic", "ara"),
        .as: ("Assamese", "asm"),
        .az: ("Azerbaijani", "aze"),
        .ba: ("Bashkir", "bak"),
        .be: ("Belarusian", "bel"),
        .bg: ("Bulgarian", "bul"),
        .bn: ("Bengali", "ben"),
        .bo: ("Tibetan", "bod"),
        .br: ("Breton", "bre"),
        .bs: ("Bosnian", "bos"),
        .ca: ("Catalan", "cat"),
        .cs: ("Czech", "ces"),
        .cy: ("Welsh", "cym"),
        .da: ("Danish", "dan"),
        .de: ("German", "deu"),
        .el: ("Greek", "ell"),
        .en: ("English", "eng"),
        .es: ("Spanish", "spa"),
        .et: ("Estonian", "est"),
        .eu: ("Basque", "eus"),
        .fa: ("Persian", "fas"),
        .fi: ("Finnish", "fin"),
        .fo: ("Faroese", "fao"),
        .fr: ("French", "fra"),
        .gl: ("Galician", "glg"),
        .gu: ("Gujarati", "guj"),
        .ha: ("Hausa", "hau"),
        .he: ("Hebrew", "heb"),
        .hi: ("Hindi", "hin"),
        .hr: ("Croatian", "hrv"),
        .ht: ("Haitian Creole", "hat"),
        .hu: ("Hungarian", "hun"),
        .hy: ("Armenian", "hye"),
        .id: ("Indonesian", "ind"),
        .is: ("Icelandic", "isl"),
        .it: ("Italian", "ita"),
        .ja: ("Japanese", "jpn"),
        .jw: ("Javanese", "jav"),
        .ka: ("Georgian", "kat"),
        .kk: ("Kazakh", "kaz"),
        .km: ("Khmer", "khm"),
        .kn: ("Kannada", "kan"),
        .ko: ("Korean", "kor"),
        .la: ("Latin", "lat"),
        .lb: ("Luxembourgish", "ltz"),
        .ln: ("Lingala", "lin"),
        .lo: ("Lao", "lao"),
        .lt: ("Lithuanian", "lit"),
        .lv: ("Latvian", "lav"),
        .mg: ("Malagasy", "mlg"),
        .mi: ("Maori", "mri"),
        .mk: ("Macedonian", "mkd"),
        .ml: ("Malayalam", "mal"),
        .mn: ("Mongolian", "mon"),
        .mr: ("Marathi", "mar"),
        .ms: ("Malay", "msa"),
        .mt: ("Maltese", "mlt"),
        .my: ("Burmese", "mya"),
        .ne: ("Nepali", "nep"),
        .nl: ("Dutch", "nld"),
        .nn: ("Norwegian Nynorsk", "nno"),
        .no: ("Norwegian", "nor"),
        .oc: ("Occitan", "oci"),
        .pa: ("Punjabi", "pan"),
        .pl: ("Polish", "pol"),
        .ps: ("Pashto", "pus"),
        .pt: ("Portuguese", "por"),
        .ro: ("Romanian", "ron"),
        .ru: ("Russian", "rus"),
        .sa: ("Sanskrit", "san"),
        .sd: ("Sindhi", "snd"),
        .si: ("Sinhala", "sin"),
        .sk: ("Slovak", "slk"),
        .sl: ("Slovenian", "slv"),
        .sn: ("Shona", "sna"),
        .so: ("Somali", "som"),
        .sq: ("Albanian", "sqi"),
        .sr: ("Serbian", "srp"),
        .su: ("Sundanese", "sun"),
        .sv: ("Swedish", "swe"),
        .sw: ("Swahili", "swa"),
        .ta: ("Tamil", "tam"),
        .te: ("Telugu", "tel"),
        .tg: ("Tajik", "tgk"),
        .th: ("Thai", "tha"),
        .tk: ("Turkmen", "tuk"),
        .tl: ("Tagalog", "tgl"),
        .tr: ("Turkish", "tur"),
        .tt: ("Tatar", "tat"),
        .uk: ("Ukrainian", "ukr"),
        .ur: ("Urdu", "urd"),
        .uz: ("Uzbek", "uzb"),
        .vi: ("Vietnamese", "vie"),
        .yi: ("Yiddish", "yid"),
        .yo: ("Yoruba", "yor"),
        .zh: ("Chinese", "zho"),
    ]
}

nonisolated struct Caption: Codable, Sendable, Identifiable, Hashable {
    let id: UUID
    let source: CaptionSource
    var text: String
    var language: Language?     // nil = couldn't classify or outside selected pool
    var isFinal: Bool
    var startedAt: Date
    var updatedAt: Date
    /// File name (no path) under the session's images/ folder. Loading happens through ChatImageStore.
    var imageFilename: String?
    /// Diarization speaker index (0-based) reported by the engine when
    /// speaker identification is enabled (Deepgram / ElevenLabs / Soniox).
    /// nil = diarization off, engine doesn't support it, or the label
    /// isn't known for this bubble yet.
    var speaker: Int?
    /// Non-speech system notice rendered as a centered divider row in
    /// the feed (e.g. a stream-resumed marker) instead of a chat bubble.
    /// Notice captions carry empty `text`; they never reach the minutes
    /// pipeline and are excluded from the CC HUD.
    var notice: Notice?

    /// Translated text in `translationLanguage`, or nil if not translated.
    /// Populated by `CaptionTranslator` when Translation mode is on. We
    /// store it here (not in a side-table) so it round-trips through the
    /// chat-history JSON without an extra file format.
    var translation: String?
    /// Target language of `translation`. Lets the renderer skip stale
    /// translations after the user changes the target language — and lets
    /// the translator re-translate without losing the previous result
    /// until the new one lands.
    var translationLanguage: Language?
    /// Original text covered by the displayed translation; may be a live prefix.
    var translatedSourceText: String?

    init(
        id: UUID = UUID(),
        source: CaptionSource,
        text: String,
        language: Language? = nil,
        isFinal: Bool = false,
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        imageFilename: String? = nil,
        speaker: Int? = nil,
        notice: Notice? = nil,
        translation: String? = nil,
        translationLanguage: Language? = nil
    ) {
        self.id = id
        self.source = source
        self.text = text
        self.language = language
        self.isFinal = isFinal
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.imageFilename = imageFilename
        self.speaker = speaker
        self.notice = notice
        self.translation = translation
        self.translationLanguage = translationLanguage
        self.translatedSourceText = translation == nil ? nil : text
    }

    // Codable: `imageFilename` is plain text, included in JSON.
    private enum CodingKeys: String, CodingKey {
        case id, source, text, language, isFinal, startedAt, updatedAt
        case imageFilename, speaker, notice
        case translation, translationLanguage, translatedSourceText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id        = try c.decode(UUID.self,        forKey: .id)
        self.source    = try c.decode(CaptionSource.self, forKey: .source)
        self.text      = try c.decode(String.self,      forKey: .text)
        self.language  = try c.decodeIfPresent(Language.self, forKey: .language)
        self.isFinal   = try c.decode(Bool.self,        forKey: .isFinal)
        self.startedAt = try c.decode(Date.self,        forKey: .startedAt)
        self.updatedAt = try c.decode(Date.self,        forKey: .updatedAt)
        self.imageFilename = try c.decodeIfPresent(String.self, forKey: .imageFilename)
        // decodeIfPresent so old chat JSONs (no translation/speaker/notice fields) still load.
        self.speaker = try c.decodeIfPresent(Int.self, forKey: .speaker)
        self.notice = try c.decodeIfPresent(Notice.self, forKey: .notice)
        self.translation         = try c.decodeIfPresent(String.self,   forKey: .translation)
        self.translationLanguage = try c.decodeIfPresent(Language.self, forKey: .translationLanguage)
        self.translatedSourceText = try c.decodeIfPresent(String.self, forKey: .translatedSourceText)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id,                forKey: .id)
        try c.encode(source,            forKey: .source)
        try c.encode(text,              forKey: .text)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encode(isFinal,           forKey: .isFinal)
        try c.encode(startedAt,         forKey: .startedAt)
        try c.encode(updatedAt,         forKey: .updatedAt)
        try c.encodeIfPresent(imageFilename,       forKey: .imageFilename)
        try c.encodeIfPresent(speaker,             forKey: .speaker)
        try c.encodeIfPresent(notice,              forKey: .notice)
        try c.encodeIfPresent(translation,         forKey: .translation)
        try c.encodeIfPresent(translationLanguage, forKey: .translationLanguage)
        try c.encodeIfPresent(translatedSourceText, forKey: .translatedSourceText)
    }
}

// MARK: - System notices

extension Caption {

    /// Non-speech timeline markers rendered as a centered divider row in
    /// the feed. Persisted with the session so the boundaries survive
    /// restarts and appear in history/export.
    nonisolated enum Notice: String, Codable, Sendable, Hashable {
        /// The engine reconnected after a network drop. The new
        /// server-side session restarts diarization — speaker labels
        /// after this marker are re-assigned and are NOT linked to
        /// labels before it.
        case streamResumed
        /// Transcription was stopped and started again. Same effect as
        /// `streamResumed` on speaker numbering.
        case transcriptionRestarted

        /// One-line human-readable text used by the feed row, "Copy all"
        /// and the transcript export.
        var message: String {
            switch self {
            case .streamResumed:
                return "Stream reconnected — speaker labels below are re-assigned and may not be the same people as earlier labels."
            case .transcriptionRestarted:
                return "Transcription restarted — speaker labels below are re-assigned and may not be the same people as earlier labels."
            }
        }
    }
}

// MARK: - Speaker presentation helpers

extension Caption {

    /// Display label for a chat-global speaker id, honouring
    /// user-assigned names from the session's `speakerNames` map.
    /// Returns nil when there is no speaker; falls back to the default
    /// "Speaker N" label (id + 1) when no custom name is set.
    static func speakerLabel(id: Int?, names: [String: String]?) -> String? {
        guard let id else { return nil }
        if let custom = names?["\(id)"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return "Speaker \(id + 1)"
    }

    /// Stable color per speaker index so the same person gets the same
    /// badge color across bubbles, sessions and windows.
    static func speakerTint(_ index: Int) -> Color {
        let palette: [Color] = [.purple, .pink, .orange, .teal, .indigo, .mint, .brown, .cyan]
        return palette[abs(index) % palette.count]
    }

    /// Renumber per-source engine speaker indices onto a chat-global
    /// sequence in first-spoken order. Engines number speakers
    /// independently per audio source (mic and system each run their own
    /// diarization session), so the raw values collide across sources —
    /// this pure mapping gives every distinct (source, voice) pair a
    /// unique id for display. Used to migrate legacy sessions that were
    /// persisted before the global map existed. Returns the possibly
    /// rewritten captions plus the derived map.
    static func renumberSpeakers(_ captions: [Caption]) -> (captions: [Caption], map: [String: Int]) {
        var map: [String: Int] = [:]
        var next = 0
        for caption in captions.sorted(by: { $0.startedAt < $1.startedAt }) {
            guard let raw = caption.speaker else { continue }
            let key = "\(caption.source.rawValue):\(raw)"
            if map[key] == nil {
                map[key] = next
                next += 1
            }
        }
        var out = captions
        for idx in out.indices {
            guard let raw = out[idx].speaker else { continue }
            out[idx].speaker = map["\(out[idx].source.rawValue):\(raw)"]
        }
        return (out, map)
    }
}
