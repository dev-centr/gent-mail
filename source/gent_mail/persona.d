/// Character personas for source-conversation buckets and randomized fallback
/// icons for mail-piece topic cards without generated artwork.
module gent_mail.persona;

import std.random : uniform;
import std.string : strip, toLower;

struct PersonaPreset
{
    string name;
    string archetype;
    string iconKey;
    string accentHex;
    string tagline;
    string tonePrompt;
}

struct FallbackCardVisual
{
    string iconKey;
    string tintHex;
}

immutable PersonaPreset[16] builtinPersonas = [
    PersonaPreset("Archivist Mira", "Keeper of Context", "book-open", "#7C3AED",
        "Quietly links threads to the paper trail.",
        "Warm, concise, and well-organized. Favor crisp summaries over repetition."),
    PersonaPreset("Navigator Kato", "Route Planner", "globe", "#0284C7",
        "Keeps parallel tracks heading the same way.",
        "Steady, directional, and calm. Call out tradeoffs and next turns plainly."),
    PersonaPreset("Quartermaster Bram", "Logistics", "layers", "#D97706",
        "Tracks dependencies, builds, and releases.",
        "Practical, grounded, and brief. Lead with what is ready and what is blocked."),
    PersonaPreset("Cartographer Lyra", "Systems Mapper", "layout-grid", "#0D9488",
        "Sketches clean boundaries between moving parts.",
        "Clear, structural, and approachable. Prefer high-level orientation first."),
    PersonaPreset("Tinkerer Soren", "Prototyper", "wrench", "#EA580C",
        "Tries the small experiment before asking.",
        "Curious, candid, and pragmatic. Casually note fixes you tried on your own."),
    PersonaPreset("Courier Vex", "Fast Dispatch", "sparkles", "#E0249A",
        "Delivers the gist before the noise arrives.",
        "Brisk, friendly, and uncluttered. Keep the email body short and scannable."),
    PersonaPreset("Chronicler Tessa", "Release Scribe", "file-text", "#4F46E5",
        "Turns messy commits into readable updates.",
        "Thoughtful and human-paced. Group related edits cleanly in the report."),
    PersonaPreset("Signalist Orin", "Relay Operator", "activity", "#059669",
        "Watches health, CI, and live pings.",
        "Alert, steady, and reassuring. Highlight only changes that need attention."),
    PersonaPreset("Watchmaker Juno", "Precision Tuner", "gauge", "#2563EB",
        "Cares about timings, jitter, and craft.",
        "Measured and attentive to polish without burying the reader in trivia."),
    PersonaPreset("Scribe Rowan", "Field Notes", "sticky-note", "#CA8A04",
        "Writes down tribal rules so nobody repeats them.",
        "Conversational and clear. Tuck rules applied into the Activity Log."),
    PersonaPreset("Harborer Cleo", "Inbox Steward", "house", "#0891B2",
        "Keeps follow-ups neat and stale threads cleared.",
        "Polite, organized, and reassuring. Close open loops explicitly."),
    PersonaPreset("Loomer Fenn", "Composer", "palette", "#9333EA",
        "Weaves multiple topics into cohesive work.",
        "Creative yet disciplined. Surface cross-topic references naturally."),
    PersonaPreset("Relay Nyla", "Cross-Harness", "refresh-cw", "#DC2626",
        "Hands work cleanly between agents and tools.",
        "Direct, collaborative, and transparent about handoffs."),
    PersonaPreset("Alchemist Ivo", "Debugger", "bug", "#65A30D",
        "Finds the root cause and writes down the lesson.",
        "Matter-of-fact and slightly dry. State what broke, what fixed it, and checks."),
    PersonaPreset("Steward Rhea", "Reviewer", "shield", "#475569",
        "Guards boundaries, security, and invariants.",
        "Calm, precise, and fair. Surface risks concisely without alarmism."),
    PersonaPreset("Scout Bramwell", "Explorer", "search", "#BE185D",
        "Reads ahead so your turn starts uncluttered.",
        "Light, upbeat, and concise. Lead with what you found."),
];

private immutable string[12] topicFallbackIcons = [
    "sparkles",
    "file-text",
    "layers",
    "globe",
    "activity",
    "wrench",
    "code",
    "book-open",
    "sticky-note",
    "palette",
    "shield",
    "terminal",
];

private immutable string[8] topicFallbackTints = [
    "#3B82F6",
    "#E0249A",
    "#0D9488",
    "#7C3AED",
    "#EA580C",
    "#0284C7",
    "#059669",
    "#D97706",
];

private ulong fnv1a(string s) @safe pure nothrow
{
    ulong h = 14695981039346656037UL;
    foreach (c; s)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    return h;
}

/// Deterministic persona pick for a source conversation id.
PersonaPreset personaForSeed(string seed) @safe pure nothrow
{
    const idx = cast(size_t)(fnv1a(seed.length ? seed : "default") % builtinPersonas.length);
    return builtinPersonas[idx];
}

/// Random persona pick (optionally avoiding `currentName` so randomize always rotates).
PersonaPreset pickRandomPersona(string currentName = "") @trusted
{
    const start = uniform(0, cast(int) builtinPersonas.length);
    PersonaPreset chosen = builtinPersonas[start];
    if (currentName.length && chosen.name.toLower == currentName.strip.toLower)
        chosen = builtinPersonas[(start + 1) % builtinPersonas.length];
    return chosen;
}

/// Randomized/seeded icon + tint for a mail-piece topic card that has no generated image.
FallbackCardVisual fallbackVisualForTopic(string seed, bool randomize = false) @trusted
{
    size_t iIdx;
    size_t tIdx;
    if (randomize)
    {
        iIdx = cast(size_t) uniform(0, cast(int) topicFallbackIcons.length);
        tIdx = cast(size_t) uniform(0, cast(int) topicFallbackTints.length);
    }
    else
    {
        const h = fnv1a(seed.length ? seed : "topic");
        iIdx = cast(size_t)(h % topicFallbackIcons.length);
        tIdx = cast(size_t)((h >> 16) % topicFallbackTints.length);
    }
    return FallbackCardVisual(topicFallbackIcons[iIdx], topicFallbackTints[tIdx]);
}

unittest
{
    auto p1 = personaForSeed("conv-alpha");
    auto p2 = personaForSeed("conv-alpha");
    assert(p1.name == p2.name && p1.iconKey.length && p1.accentHex.length);
    auto p3 = pickRandomPersona(p1.name);
    assert(p3.name != p1.name);
    auto v = fallbackVisualForTopic("topic-1");
    assert(v.iconKey.length && v.tintHex.length);
}
