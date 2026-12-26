import Foundation
/// Incomplete-eval sentence shared by hook voice and TTY copy.
public let incompleteEvalSentence =
    "rv could not finish evaluating this command. Run it in Terminal."

/// Hook voice for the observe floor (`IndeterminateReason.observeUnanalyzable`).
public let observeUnanalyzableSentence =
    "rv could not see what this command runs, so watch mode sends it to Terminal. Run it in Terminal."

/// Hook voice for `IndeterminateReason.budgetExhausted`: the matcher ran out
/// of its time budget, usually on a very long or deeply nested command. Says
/// so, so a benign long command does not read as a crash.
public let budgetExhaustedSentence =
    "rv ran out of time checking this long or complex command, so it could not tell whether it is safe. Split it into smaller commands, or run it in Terminal."

/// Self-protection (`IndeterminateReason.selfProtection`): rv finished;
/// the command changes rv itself, which only the owner may do.
public let selfProtectionSentence =
    "rv protects itself: agents can't change rv's own settings. Only you can, by typing it in your own terminal."

/// `IndeterminateReason.commandTooLarge`: the command is past rv's size cap.
public let commandTooLargeSentence =
    "rv can't check a command this large, so it could not tell whether it is safe. Split it into smaller commands, or run it in Terminal."

/// `IndeterminateReason.corePacksUnavailable`: rv's own rules did not load.
public let corePacksUnavailableSentence =
    "rv's core rules did not load, so it could not check this command. Run rv doctor to see why, or run it in Terminal."

/// `IndeterminateReason.inlineProgramNeedsJudge`: a program written inside
/// the command (python -c, node -e, awk, sed) that rv could not read.
public let inlineProgramNeedsJudgeSentence =
    "rv could not read the program written inside this command, which may start programs, delete files or read secrets. Run it in Terminal."

/// `IndeterminateReason.packageScriptUnresolved`: a package runner (npm,
/// pnpm, yarn, bun) whose scripts rv could not follow.
public let packageScriptUnresolvedSentence =
    "rv could not tell which package scripts this runs, because the command may change them first or rv can't find them. Run it in Terminal."

/// `IndeterminateReason.unresolvedInvocation`: the program is not known
/// from the command line (a variable, a shell function, eval, a git alias).
public let unresolvedInvocationSentence =
    "rv could not tell which program this command runs, because its name is only known when it runs. Run it in Terminal."

/// `IndeterminateReason.secretSearchUnfinished`: a search through folders
/// too big, or too slow to answer, for rv to look at every file name first.
public let secretSearchUnfinishedSentence =
    "rv ran out of time looking for secret files in the folders this command prints from. Search a smaller folder, or run it in Terminal."

/// The sentence a person reads for an indeterminate verdict: each reason
/// has its own, so no verdict reads as an unexplained "could not finish".
public func indeterminateSentence(_ reason: IndeterminateReason) -> String {
    switch reason {
    case .selfProtection: selfProtectionSentence
    case .observeUnanalyzable: observeUnanalyzableSentence
    case .budgetExhausted: budgetExhaustedSentence
    case .commandTooLarge: commandTooLargeSentence
    case .corePacksUnavailable: corePacksUnavailableSentence
    case .inlineProgramNeedsJudge: inlineProgramNeedsJudgeSentence
    case .packageScriptUnresolved: packageScriptUnresolvedSentence
    case .unresolvedInvocation: unresolvedInvocationSentence
    case .secretSearchUnfinished: secretSearchUnfinishedSentence
    }
}

/// Text a person or a client reads. Control characters stay inside the field,
/// so a value cannot redraw the screen or start a line. A literal backslash
/// is doubled before a control is written as `\n` or `\uXXXX`, so the escape
/// text is not the same field as the control.
public enum DisplayedText {
    /// Scalars that must never reach a display raw: C0/C1/DEL controls, line
    /// and paragraph separators, and format characters (bidi marks and
    /// overrides, zero-width and invisible tag characters). Category-based,
    /// so a scalar nobody enumerated is still escaped. The joiners and the
    /// soft hyphen are exempt: they are legitimate text (emoji sequences,
    /// Persian/Indic shaping) and cannot reorder a line.
    public static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x200C, 0x200D: return false
        default: break
        }
        if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// Stricter than `needsEscape`, for text the device owner approves:
    /// every non-ASCII scalar that can render as nothing or as a plain
    /// space is escaped too, including the joiners and variation selectors
    /// `needsEscape` lets through for ordinary display. Covers every
    /// Default_Ignorable code point, every non-ASCII whitespace, and the
    /// blank-looking letters (Hangul fillers, the braille blank, the
    /// halfwidth filler) that are neither.
    public static func needsApprovalEscape(_ scalar: Unicode.Scalar) -> Bool {
        if needsEscape(scalar) { return true }
        guard scalar.isASCII == false else { return false }
        let properties = scalar.properties
        if properties.isDefaultIgnorableCodePoint || properties.isWhitespace { return true }
        switch scalar.value {
        case 0x115F, 0x1160, 0x2800, 0x3164, 0xFFA0: return true
        default: return false
        }
    }

    public static func field(_ text: String) -> String {
        escaped(text, needsEscape: needsEscape, escapeQuote: false)
    }

    /// `field` with `needsApprovalEscape`, and `"` shown as `\"`, for
    /// approval prompts: the text goes inside quotes, so a value cannot
    /// close the quote and append a fake suffix (cwd, rule, code).
    public static func approvalField(_ text: String) -> String {
        escaped(text, needsEscape: needsApprovalEscape, escapeQuote: true)
    }

    /// `approvalField` with quotes as they are, for text shown on its own line.
    public static func approvalText(_ text: String) -> String {
        escaped(text, needsEscape: needsApprovalEscape, escapeQuote: false)
    }

    private static func escaped(
        _ text: String, needsEscape: (Unicode.Scalar) -> Bool, escapeQuote: Bool
    ) -> String {
        var escaped = ""
        for scalar in text.unicodeScalars {
            if scalar.value == 0x5C {
                escaped += "\\\\"
                continue
            }
            if escapeQuote, scalar.value == 0x22 {
                escaped += "\\\""
                continue
            }
            switch scalar.value {
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            default:
                if needsEscape(scalar) {
                    escaped += "\\u" + scalar.value.paddedDigits(width: 4, radix: 16)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped
    }

    /// `JSONEncoder` writes ESC as `\u001b` and leaves separators, bidi
    /// controls, and other format scalars raw inside strings. Escaping those
    /// scalars after encoding keeps one JSON value (and one line for
    /// NEL/LS-splitting consumers) without fielding the text first. Astral
    /// scalars are written as surrogate-pair escapes, as JSON requires.
    public static func escapeJSONScalars(_ text: String) -> String {
        var escaped = ""
        escaped.unicodeScalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if needsEscape(scalar), scalar.value >= 0x80 {
                for unit in String(scalar).utf16 {
                    escaped += "\\u" + unit.paddedDigits(width: 4, radix: 16)
                }
            } else {
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }
}

/// Slash display (`core.git/reset-hard`); `RuleID.rawValue` is colon (`core.git:reset-hard`).
package func displayRuleID(_ ruleID: RuleID) -> String {
    ruleID.slashDisplay
}
