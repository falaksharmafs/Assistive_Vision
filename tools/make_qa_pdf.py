#!/usr/bin/env python3
"""
Generate the project question-and-answer document as a PDF.

    python tools/make_qa_pdf.py

Produces docs/Assistive_Vision_QA.pdf — anticipated evaluation questions with
answers grounded in what the system actually does, including the parts that
do not work well. Examiners probe weaknesses; claiming there are none is the
fastest way to lose credibility.
"""

from pathlib import Path

from reportlab.lib import colors
from reportlab.lib.enums import TA_JUSTIFY
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle, getSampleStyleSheet
from reportlab.lib.units import mm
from reportlab.platypus import (
    HRFlowable,
    PageBreak,
    Paragraph,
    SimpleDocTemplate,
    Spacer,
)

OUT = Path("docs/Assistive_Vision_QA.pdf")

INK = colors.HexColor("#1A1A1A")
ACCENT = colors.HexColor("#0A5FB4")
MUTED = colors.HexColor("#5A5A5A")
RULE = colors.HexColor("#C8D4E4")


# (section title, [(question, answer), ...])
CONTENT: list[tuple[str, list[tuple[str, str]]]] = [
    ("1. Project Overview", [
        ("What is this project?",
         "An assistive navigation system for blind and low-vision users. A wearable "
         "ESP32-CAM streams video over Wi-Fi to an Android phone, which runs object "
         "detection, depth estimation, banknote recognition and text recognition on "
         "the stream, and reports what matters through speech and vibration."),

        ("Why split it across two devices instead of just using the phone's camera?",
         "A chest-mounted camera points where the user walks, hands-free, while the "
         "phone stays pocketed. Holding a phone up to navigate occupies a hand that "
         "is likely already holding a cane, and points wherever the arm happens to "
         "be aimed. The split also lets the camera be cheap and replaceable while "
         "the compute lives on hardware the user already owns."),

        ("Who is it for, and what problem does it solve?",
         "Blind and low-vision pedestrians. A white cane detects ground-level "
         "obstacles within about a metre. It does not detect obstacles at head "
         "height, does not tell you what something is, cannot read a sign, and "
         "cannot identify a banknote. This system covers that gap. It is an "
         "addition to the cane, not a replacement."),

        ("Why Indian currency specifically?",
         "Indian banknotes of different denominations are similar in size, and the "
         "tactile identification marks wear off with circulation. Identifying notes "
         "is a documented, daily difficulty. The RBI's own MANI app exists for this "
         "reason, which also means currency recognition is table stakes rather than "
         "a differentiator — it must work well, but it is not the novel part."),
    ]),

    ("2. System Architecture", [
        ("Walk through the data flow.",
         "The ESP32-CAM serves an MJPEG stream over HTTP. The phone reads it and "
         "splits the byte stream into JPEG frames on the SOI/EOI markers. Each frame "
         "goes three ways: straight to the screen for preview, to a background "
         "isolate for the neural networks, and periodically to ML Kit for text "
         "recognition. The isolate returns detections, which a guidance engine turns "
         "into at most one spoken sentence, plus a vibration intensity."),

        ("Why is the inference in a separate isolate?",
         "Dart is single-threaded per isolate. Decoding a JPEG, letterboxing it to "
         "320x320 and running two neural networks on the UI isolate blocks the "
         "widget tree, so the preview stutters even when the models keep up. The "
         "isolate owns the interpreters for their whole lifetime, because building "
         "a TFLite interpreter costs tens of milliseconds and must not happen per "
         "frame."),

        ("How do you handle frames arriving faster than you can process them?",
         "Backpressure, not queueing. At most one frame is in flight and one "
         "waiting, and a newly arrived frame replaces the waiting one rather than "
         "joining a queue. Stale frames are worthless to someone walking — better "
         "to skip three frames and analyse the fourth than to narrate the past. A "
         "queue would grow unboundedly and increase latency exactly when the system "
         "is under load."),

        ("Why are display FPS and inference FPS reported separately?",
         "They are genuinely different numbers and conflating them hides the "
         "bottleneck. The preview runs at the camera's full rate while the models "
         "analyse a subset. A single averaged 'FPS' number would have masked the "
         "fact that the UI thread, not the model, was the original bottleneck."),
    ]),

    ("3. Object Detection", [
        ("Which model, and why?",
         "YOLOv8n via TensorFlow Lite. The 'n' (nano) variant is the smallest of "
         "the family — on a mid-range phone, larger variants cannot sustain a usable "
         "frame rate. Accuracy matters less here than latency: a correct warning "
         "that arrives two seconds late is not a warning."),

        ("Explain the letterboxing.",
         "The camera is 4:3 and the model input is square. A plain resize distorts "
         "the image, which skews both box shape and the left/right direction spoken "
         "aloud. Letterboxing scales by the smaller ratio and pads the remainder "
         "with grey (value 114, the YOLO convention). Box coordinates are then "
         "mapped back through the same transform so they align with the original "
         "frame."),

        ("How are the model's outputs decoded?",
         "The output tensor is [1, 4+numClasses, numAnchors] — typically "
         "[1, 84, 8400]. For each of the 8400 anchors, the first four channels are "
         "the box centre and size, and the remaining 80 are class scores. The best "
         "class above threshold is kept, then class-aware non-max suppression "
         "removes duplicates."),

        ("Why class-aware NMS rather than plain NMS?",
         "Plain NMS suppresses any overlapping boxes. A person sitting on a chair "
         "produces two genuinely overlapping boxes of different classes, and "
         "suppressing the person would be a safety-relevant loss. Suppression is "
         "therefore only applied between boxes of the same class."),

        ("What bugs did you find in the detection pipeline?",
         "Three that each broke detection outright. First, a sigmoid was applied to "
         "class scores that YOLOv8 exports already sigmoid — squashing every score "
         "into [0.5, 0.73] so all 8400 anchors passed threshold, meaning NMS was "
         "suppressing noise rather than filtering detections. Second, box "
         "coordinates were treated as normalised while the model emitted "
         "input-pixel space, a silent 640x error. Third, the frame-skipping "
         "condition tested a counter that was never incremented."),
    ]),

    ("4. Depth Estimation", [
        ("Why add depth when you already have bounding boxes?",
         "Two reasons. The larger one is that a detector can only report classes it "
         "was trained on, and COCO's 80 classes do not include walls, poles, gates, "
         "kerbs, steps, open drains, low branches or parked scooters — which is most "
         "of what a blind pedestrian actually walks into. A depth map does not care "
         "what something is called. The second is ranking: box area is a poor "
         "proximity proxy across classes, since a bus fifty metres away has a larger "
         "box than a chair two metres away."),

        ("Which depth model?",
         "MiDaS v2.1 small, TFLite, 256x256 input. It is a monocular depth network, "
         "so it needs no stereo pair or depth sensor — which matters because the "
         "hardware is a single cheap camera."),

        ("Can MiDaS give distance in metres?",
         "No, and this is the most important limitation to state plainly. MiDaS "
         "outputs relative inverse depth on an arbitrary scale that changes from "
         "frame to frame. Reading a number straight off it and announcing '2.3 "
         "metres' would be fabricated precision. For a user deciding whether to step "
         "forward, a confidently wrong distance is more dangerous than an honest "
         "'close'."),

        ("So how do you produce metres at all?",
         "By anchoring the scale against objects of known real size. A person is "
         "about 1.7 m tall, a car about 1.5 m. Pinhole geometry converts their pixel "
         "height into a distance estimate, and that distance paired with their depth "
         "reading fixes the scale constant for the frame, smoothed across frames "
         "with an exponential moving average. Accuracy is roughly tens of percent, "
         "so distances are always spoken as coarse ranges — 'about two metres away' "
         "— never decimals. When nothing of known size is visible, the system says "
         "'close' rather than guessing."),

        ("What does depth cost you in performance?",
         "MiDaS is a full encoder-decoder, not a lightweight detection head, so it "
         "is the most expensive stage in the pipeline. It runs on every other "
         "analysed frame; obstacles do not appear and vanish between consecutive "
         "frames, so halving the rate recovers most of the cost. It is also skipped "
         "entirely during an explicit currency check, where latency matters more."),
    ]),

    ("5. Currency Recognition", [
        ("How does it work?",
         "A MobileNetV2 classifier fine-tuned on an Indian currency dataset, "
         "exported to TFLite, running on centre-cropped frames. It runs "
         "automatically in the background and can also be triggered explicitly."),

        ("Your classifier has a 'none' class. Why?",
         "This is the single most important design decision in the feature. Softmax "
         "always sums to one, so a classifier trained only on denominations must "
         "output some denomination for any input — point it at a wall and it "
         "confidently reports a note. Running that continuously would announce "
         "garbage constantly, which for a blind user is worse than having no feature "
         "at all. The 'none' class gives the model a way to abstain."),

        ("What else prevents false positives?",
         "Three further gates. A confidence threshold of 0.85 plus a margin of 0.25 "
         "over the runner-up rejects ambiguous frames. Temporal voting requires four "
         "consecutive classifications to agree before anything is spoken, and then a "
         "latch prevents re-announcing until the note has been absent for six reads. "
         "A cheap saturation pre-gate skips the classifier entirely on plainly empty "
         "scenes so the common case costs almost nothing."),

        ("You also have an on-demand mode with weaker thresholds. Isn't that "
         "inconsistent?",
         "They solve different problems. In automatic mode a wrong announcement is "
         "unprompted and misleading, so silence is the correct failure. When the "
         "user has deliberately asked, silence is simply broken — they are standing "
         "there holding a note, unable to distinguish 'no note found' from 'the app "
         "has frozen'. Intent is certain, so the bar drops to 0.70 with two "
         "agreeing frames, the latch is bypassed, and failure is spoken aloud with a "
         "suggestion. The 'none' class is never overridden in either mode; relaxing "
         "that would be inventing money."),

        ("What is 'camera simulation' in your training script?",
         "The positive classes come from a public dataset as clean, sharp "
         "photographs. The negative class is captured from the ESP32 itself: soft, "
         "noisy, heavily compressed. Given those distributions, the cheapest feature "
         "for the network to learn is not what a banknote looks like — it is "
         "'sharp equals note, soft equals not a note'. That shortcut yields "
         "excellent validation accuracy and a model that fails completely in the "
         "field, because every real note seen through the camera is soft. The "
         "augmentation randomly destroys resolution and adds sensor noise so the "
         "shortcut is unavailable and the model must use colour, layout and the "
         "printed numeral."),

        ("How did you handle class imbalance?",
         "The dataset has about 651 images of ten-rupee notes and 102 of "
         "two-thousand — a 6.4x imbalance. Untreated, the model minimises loss by "
         "rarely predicting the rare classes, so two-thousand notes would seldom be "
         "identified with no indication why. Loss is weighted inversely to class "
         "frequency. Separately, old and new note designs are merged, since the user "
         "needs the denomination, not the series."),
    ]),

    ("6. Text Recognition", [
        ("How is text reading implemented?",
         "Google ML Kit text recognition, on-device. Two modes: an always-on instant "
         "mode for signs encountered while walking, and an explicit document mode "
         "for mail, bills and labels."),

        ("Continuous OCR would talk constantly. How is that handled?",
         "Text is everywhere — every poster, label and screen in view. Instant mode "
         "runs at about 1 Hz and only speaks when the same text has been seen twice "
         "consecutively, meaning the camera is genuinely pointed at it, and has not "
         "been read within a 20-second cooldown. Blocks that are too small to be "
         "legible at the camera's resolution are discarded rather than read as "
         "garbage."),

        ("What does document mode add?",
         "Framing guidance, which is what makes document OCR usable without sight. A "
         "sighted user frames a page by looking at it. A blind user cannot, so "
         "without help they get half-pages and cut-off columns and have no way to "
         "diagnose why the text is wrong. The system measures the recognised text "
         "region and speaks corrections — 'move closer', 'move left', 'hold steady' "
         "— then reads once framing is stable across several frames."),

        ("Why use text blocks rather than detecting page edges?",
         "Edge detection is unreliable on a page lying on a similarly coloured "
         "surface. The recognised text region is a more robust proxy precisely "
         "because it measures the thing we actually care about — the text — rather "
         "than the paper it sits on."),

        ("Why sort the text blocks?",
         "ML Kit returns blocks in detection order, not reading order. Read aloud "
         "raw, a two-column page interleaves its columns into nonsense. Blocks are "
         "sorted into approximate rows, then left-to-right within each row."),

        ("Does it support Indian languages?",
         "Yes. The Devanagari recogniser is bundled alongside Latin, and the script "
         "follows the user's speech language setting. This matters because Indian "
         "signage, bus boards, medicine labels and government notices are routinely "
         "Hindi or Marathi, and a Latin-only recogniser skips them silently — the "
         "user gets no indication that there was text it could not read."),
    ]),

    ("7. Speech and Guidance Design", [
        ("How do you decide what to say?",
         "A hazard weight per class, multiplied by a proximity term and a centrality "
         "term. Class matters because a car and a bottle at the same distance are "
         "not the same event. Centrality matters because something dead ahead will "
         "be walked into while something at the frame edge will be walked past. Only "
         "the single highest-scoring item is spoken."),

        ("Why only one item?",
         "Constant narration is exhausting and, more importantly, masks "
         "environmental sound that a blind pedestrian actively relies on for "
         "navigation. Speech occupies the same channel the user needs for traffic. "
         "The design goal is to say as little as possible while still being useful."),

        ("Explain the speech priority system.",
         "Utterances are ranked ambient, normal, important and urgent. Urgent speech "
         "interrupts whatever is playing. Tagged utterances supersede earlier ones "
         "with the same tag, so a stale obstacle warning never plays after a fresher "
         "one. The original implementation simply dropped anything arriving within "
         "two seconds of the last utterance, which silently discarded whatever "
         "mattered most — a hazard warning landing 1.9 seconds after 'path clear' "
         "just vanished."),

        ("Document reading produces many utterances. Doesn't the queue drop them?",
         "Batched utterances are exempt from backlog pruning and staleness expiry. "
         "The pruning exists to stop navigation chatter piling up; applied to a page "
         "it would silently drop the middle of the text the user explicitly asked "
         "for. A batch is different in kind — order matters and nothing may be "
         "dropped for being late — so it is handled separately and is cancellable as "
         "a group."),

        ("Why vibration as well as speech?",
         "Speech fails exactly where the device is most needed: traffic, crowds, "
         "rain. Haptics keep working there and convey proximity continuously without "
         "occupying the user's hearing. Pulse rate encodes distance, like a parking "
         "sensor — rate is easier to read through a pocket than amplitude, and works "
         "on devices without amplitude control."),
    ]),

    ("8. Performance Engineering", [
        ("What were the main performance problems?",
         "Four. Inference ran on the UI isolate. The model input was built as a "
         "nested List of Dart doubles — about 1.2 million boxed objects per frame — "
         "and the output was read back into a 705,600-element nested list. Every "
         "frame was decoded to a bitmap and then re-encoded to JPEG purely to "
         "display it, despite arriving as JPEG. And setState was called per frame, "
         "rebuilding the entire widget tree twenty times a second."),

        ("How were they fixed?",
         "Inference moved to a dedicated isolate. Input and output cross the FFI "
         "boundary as flat typed buffers — one reused Float32List in, one typed view "
         "out, no boxing. The preview displays the JPEG bytes the camera already "
         "sent, so the decode-encode round trip is gone; decoding now happens once, "
         "in the isolate, only for frames actually analysed. Per-frame state moved "
         "into ValueNotifiers behind RepaintBoundaries so only the preview and the "
         "box overlay rebuild, with the rest of the interface refreshing once a "
         "second."),

        ("What frame rate do you achieve?",
         "Display 15-20 FPS, inference roughly 8-15 FPS on a mid-range phone. These "
         "are deliberately different numbers: a blind user needs smooth, timely "
         "audio, not twenty inferences per second. Camera resolution, model input "
         "size and delegate availability all shift the inference figure."),

        ("Why 320x320 model input rather than 640x640?",
         "Four times less computation, and at the camera's resolution almost nothing "
         "is lost — the frame is being upscaled to reach 640 anyway. The code reads "
         "the input size from the model, so swapping the export requires no code "
         "change."),
    ]),

    ("9. Accessibility and Interaction", [
        ("How does a blind user operate the app?",
         "Gestures are global — they work anywhere on screen, so nothing has to be "
         "located first. One tap describes the scene, two taps switch mode, two "
         "fingers trigger a currency check, and press-and-hold silences everything. "
         "Volume-down twice duplicates the currency check so it works with the phone "
         "pocketed. Every mode announces itself on entry, because there is no visual "
         "confirmation to fall back on."),

        ("Why is press-and-hold the silence control?",
         "It is the most important control in a talking application. There must "
         "always be a way to make it stop — if the app is talking over something the "
         "user needs to hear, that is a safety problem, not an annoyance."),

        ("Why does currency not require a mode switch?",
         "Money is handed to you without warning, often with hands full and a cane "
         "in the other. Requiring a mode change first would make the feature useless "
         "at the moment it is needed. The explicit trigger exists in addition, for "
         "when the user wants a deliberate, reliable check."),

        ("Why not consume the volume key event?",
         "Consuming it would stop the system changing volume. For an application "
         "whose entire output is speech, removing volume control is a worse harm "
         "than the minor oddity of volume shifting one step when triggering a check. "
         "It is a considered trade, not an oversight."),

        ("Why is there a screen at all?",
         "For sighted helpers, for setup, and for development. A family member, "
         "teacher or technician configuring the device benefits from seeing what the "
         "camera sees and what is being detected. The screen is never required for "
         "operation."),
    ]),

    ("10. Safety and Ethics", [
        ("Is this safe to rely on?",
         "It is an aid, not a replacement for a cane, guide dog or the user's own "
         "judgement. That framing is built into the product, not just the "
         "documentation: the system reports observations rather than issuing "
         "instructions, and prefers admitting uncertainty to guessing."),

        ("You detect traffic signals. Isn't that dangerous?",
         "It would be if presented as permission to cross, which is why it is not. "
         "The system cannot tell which signal governs the user's crossing, cannot "
         "distinguish pedestrian from vehicle signals, and cannot tell whether "
         "traffic is actually stopping — and Indian traffic conditions make all "
         "three worse. Output is phrased as an observation, green is reported with a "
         "higher confidence bar than red, ambiguity produces silence rather than a "
         "guess, and a green reading is always paired with a reminder to check "
         "traffic. Getting a red wrong is inconvenient; getting a green wrong is "
         "lethal, and the asymmetry is designed in."),

        ("What happens if the camera disconnects?",
         "It is announced immediately as an urgent interruption, and guidance stops. "
         "The original implementation froze on the last frame with no indication — "
         "for a user relying on this to walk, silently presenting a stale world is "
         "the worst possible failure mode. Reconnection is automatic with backoff."),

        ("You mention a caregiver monitoring feature. What are the concerns?",
         "Location tracking of a disabled adult by family is a surveillance "
         "capability. Framed well it is safety infrastructure; framed badly it is "
         "monitoring imposed on someone who cannot see what is being shared about "
         "them. The design position is that the user opts in — not the caregiver — "
         "that consent is revocable from the device by voice without assistance, and "
         "that the device periodically announces aloud when sharing is active, since "
         "a user who cannot see a status indicator has no other way to know."),
    ]),

    ("11. Limitations", [
        ("What are the honest weaknesses?",
         "Camera resolution is the binding constraint: at low resolution, small "
         "print is unreadable and fine banknote detail is absent. Detection is "
         "limited to COCO's 80 classes, with depth partially compensating. Distances "
         "are approximate and only available when something of known size is "
         "visible. The system depends on Wi-Fi range and on phone battery, which "
         "drains quickly since the phone does all the computation. Performance in "
         "strong backlight is poor."),

        ("What conditions does it handle badly?",
         "Bright direct sunlight and strong backlighting wash out the sensor. Rain "
         "on the lens degrades everything. Fast head or body movement produces "
         "motion blur that defeats both OCR and currency recognition. Crowded scenes "
         "produce many detections, and speaking only the highest-priority one means "
         "genuinely relevant items go unmentioned."),

        ("What would you do differently?",
         "Specify the camera resolution before choosing the downstream features — "
         "document reading was designed against a stream that turned out to be too "
         "low-resolution to support it well. And gather field data earlier: several "
         "thresholds are reasoned estimates that have not yet been validated against "
         "real usage."),
    ]),

    ("12. Future Work", [
        ("What comes next?",
         "A physical button on the camera mount for SOS and mode switching, which is "
         "more dependable than voice in noise and works with the phone pocketed. "
         "Voice-only onboarding, since first-run setup currently assumes sight. "
         "Local logging of flagged hazards to validate the threshold choices against "
         "real usage. An opt-in caregiver view. Voice commands, with the caveat that "
         "the recogniser hearing the app's own speech is a genuine obstacle."),

        ("How would you evaluate it properly?",
         "Detection metrics alone are insufficient — the system can score well and "
         "still be unusable. The measures that matter are time-to-warning before an "
         "obstacle, false-alarm rate per hour of walking, currency accuracy under "
         "realistic lighting rather than dataset conditions, and whether users can "
         "operate it without sighted help. All of that requires trials with blind "
         "users, which is the necessary next step."),
    ]),
]


def build() -> None:
    OUT.parent.mkdir(parents=True, exist_ok=True)

    doc = SimpleDocTemplate(
        str(OUT),
        pagesize=A4,
        leftMargin=22 * mm,
        rightMargin=22 * mm,
        topMargin=20 * mm,
        bottomMargin=20 * mm,
        title="Assistive Vision - Project Questions and Answers",
        author="Assistive Vision",
    )

    base = getSampleStyleSheet()

    title_style = ParagraphStyle(
        "TitleBig", parent=base["Title"], fontSize=24, leading=29,
        textColor=ACCENT, spaceAfter=6,
    )
    subtitle_style = ParagraphStyle(
        "Sub", parent=base["Normal"], fontSize=11.5, leading=16,
        textColor=MUTED, alignment=TA_JUSTIFY, spaceAfter=4,
    )
    section_style = ParagraphStyle(
        "Section", parent=base["Heading1"], fontSize=14.5, leading=18,
        textColor=ACCENT, spaceBefore=15, spaceAfter=7,
    )
    q_style = ParagraphStyle(
        "Q", parent=base["Normal"], fontSize=11, leading=15,
        textColor=INK, fontName="Helvetica-Bold",
        spaceBefore=9, spaceAfter=3,
    )
    a_style = ParagraphStyle(
        "A", parent=base["Normal"], fontSize=10.5, leading=15.5,
        textColor=INK, alignment=TA_JUSTIFY, spaceAfter=3,
        leftIndent=6,
    )

    story = []

    # ---- Cover ----
    story.append(Spacer(1, 45 * mm))
    story.append(Paragraph("Assistive Vision", title_style))
    story.append(Paragraph(
        "Wearable Navigation Aid for Blind and Low-Vision Users", subtitle_style))
    story.append(Spacer(1, 5 * mm))
    story.append(HRFlowable(width="100%", thickness=1.1, color=RULE))
    story.append(Spacer(1, 5 * mm))
    story.append(Paragraph("Project Questions and Answers", ParagraphStyle(
        "CoverQA", parent=base["Normal"], fontSize=14, leading=19,
        textColor=INK)))
    story.append(Spacer(1, 8 * mm))
    story.append(Paragraph(
        "Anticipated evaluation questions with answers grounded in what the "
        "system actually does. Sections 10 and 11 cover safety limits and "
        "known weaknesses. Those are included deliberately: examiners probe "
        "for weaknesses, and a project that claims to have none is less "
        "credible than one that states them precisely.",
        subtitle_style))
    story.append(Spacer(1, 10 * mm))
    story.append(Paragraph(
        "ESP32-CAM &nbsp;|&nbsp; Flutter &nbsp;|&nbsp; YOLOv8n &nbsp;|&nbsp; "
        "MiDaS &nbsp;|&nbsp; MobileNetV2 &nbsp;|&nbsp; ML Kit",
        ParagraphStyle("Stack", parent=base["Normal"], fontSize=9.5,
                       textColor=MUTED)))
    story.append(PageBreak())

    # ---- Contents ----
    story.append(Paragraph("Contents", section_style))
    for section, pairs in CONTENT:
        story.append(Paragraph(
            f"{section} &nbsp;<font color='#8899AA'>({len(pairs)} questions)</font>",
            ParagraphStyle("TOC", parent=base["Normal"], fontSize=10.5,
                           leading=17, textColor=INK)))
    total = sum(len(p) for _, p in CONTENT)
    story.append(Spacer(1, 5 * mm))
    story.append(Paragraph(
        f"<b>{total} questions across {len(CONTENT)} sections.</b>", a_style))
    story.append(PageBreak())

    # ---- Body ----
    for section, pairs in CONTENT:
        story.append(Paragraph(section, section_style))
        story.append(HRFlowable(width="100%", thickness=0.7, color=RULE))
        for question, answer in pairs:
            story.append(Paragraph(f"Q. {question}", q_style))
            story.append(Paragraph(answer, a_style))
        story.append(Spacer(1, 3 * mm))

    def footer(canvas, doc_):
        canvas.saveState()
        canvas.setFont("Helvetica", 8)
        canvas.setFillColor(MUTED)
        canvas.drawString(22 * mm, 12 * mm, "Assistive Vision - Q&A")
        canvas.drawRightString(A4[0] - 22 * mm, 12 * mm, f"{doc_.page}")
        canvas.restoreState()

    doc.build(story, onFirstPage=footer, onLaterPages=footer)
    print(f"wrote {OUT}  ({total} questions, {len(CONTENT)} sections)")


if __name__ == "__main__":
    build()
