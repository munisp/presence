/**
 * NFR-27: localisation without code changes.
 *
 * The SRS: English at launch; the client MUST be localisable without
 * code changes; two additional locales follow within three months of
 * launch.
 *
 * What is enforceable without a device lands here as the copy contract:
 *
 *   1. ONE registry — every user-facing shell string is a key in
 *      {@link ENGLISH_COPY}, the launch-locale baseline. A surface never
 *      hard-codes a sentence; it resolves one. (Module-internal pinned
 *      legal sentences stay pinned in their owning modules; they are
 *      registry-adjacent contract text, not free copy.)
 *   2. Locales are DATA — a {@link LocaleBundle} is a tag plus a string
 *      map. Adding a locale is constructing data and calling
 *      {@link resolveCopy}; no code path changes. {@link copyHonoursNfr27}
 *      proves it by registering a synthetic locale at runtime and
 *      observing the override resolve.
 *   3. English is the floor — {@link resolveCopy} falls back to the
 *      English baseline for any key a bundle does not translate, so a
 *      partial locale degrades to English, never to a raw key or a blank
 *      string.
 *   4. Fail closed — an unknown key resolves to null (a surface renders
 *      nothing rather than leaking a registry key), and an unreadable
 *      bundle or malformed tag is treated as English.
 *   5. Launch readiness — {@link localeCoverage} reports exactly which
 *      keys a locale is missing; {@link localeIsLaunchReady} requires
 *      full coverage, which is the bar the two post-launch locales must
 *      clear inside their three-month window.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
 */

/** NFR-27: the launch locale. */
export const LAUNCH_LOCALE = "en";

/**
 * NFR-27: the post-launch commitment — two additional locales within
 * three months. The capability is proven here; scheduling the two packs
 * is the ops half of the requirement.
 */
export const ADDITIONAL_LOCALES_COMMITTED = 2;
export const ADDITIONAL_LOCALES_WINDOW_MONTHS = 3;

/**
 * BCP-47-lite: a primary language subtag of two or three lowercase
 * letters, optionally followed by a script (four letters, title case)
 * and/or a region (two uppercase letters or three digits), hyphen
 * separated. "en", "en-GB", "zh-Hant-TW" pass; garbage fails.
 */
export const LOCALE_TAG_PATTERN = /^[a-z]{2,3}(-[A-Z][a-z]{3})?(-([A-Z]{2}|[0-9]{3}))?$/;

/** The English launch baseline — every user-facing shell string by key. */
export const ENGLISH_COPY: Readonly<Record<string, string>> = {
  "app.title": "Presence",
  "app.subtitle": "Be where your people are.",
  "presence.checkin.cta": "Check in with a venue code",
  "presence.publish.refused":
    "Precise location is off — presence stays unpublished until you enable it or check in.",
  "power.reduced.notice": "Reduced power: presence refreshes every ten minutes.",
  "offer.expired": "This offer has expired.",
  "report.cta": "Report",
  "block.cta": "Block",
  "settings.delete-account": "Delete account",
  // UI shell (b47): screen titles, mode labels, tray and gesture copy.
  "ui.discovery.title": "Discovery",
  "ui.mode.pairs": "Pairs",
  "ui.mode.rooms": "Rooms",
  "ui.mode.tables": "Tables",
  "ui.refresh": "Refresh",
  "ui.back": "Back",
  "ui.safety.tray": "Safety",
  "ui.safety.withdraw": "Withdraw consent",
  "ui.safety.privacy": "Privacy controls",
  "ui.thread.title": "Conversation",
  "ui.checkin.title": "Venue check-in",
  "ui.settings.title": "Settings",
  "ui.match.title": "Match",
  "ui.wave.hold": "Hold to wave",
  "ui.thread.send": "Send",
  "ui.thread.revoke": "Revoke",
  "ui.thread.close-offer": "Close offer",
  "ui.thread.delete-local": "Delete local copy",
  "ui.thread.leave": "Leave",
  // SRS Addendum 001 (b48) — identity assurance surfaces.
  "ui.identity.status-title": "Identity & verification",
  "ui.kyc.status.pending": "Verification in progress",
  "ui.kyc.status.verified": "Verified",
  "ui.kyc.status.rejected": "Verification declined",
  "ui.kyc.status.suspended": "Verification suspended",
  "ui.avatar.choose": "Choose your symbol",
  "ui.avatar.cooldown": "Your symbol can change once a day",
  "ui.avatar.locked": "Your symbol stays while a conversation is open",
  // SRS Addendum 001 (b49) — P2P transfer surfaces (AMD-PAY).
  "ui.transfer.title": "Send money",
  "ui.transfer.fee": "Transfer fee",
  "ui.transfer.accept": "Accept transfer",
  "ui.transfer.decline": "Decline transfer",
  "ui.transfer.cancel": "Cancel transfer",
  "ui.transfer.dispute": "Report a problem",
  "ui.transfer.kyc-required": "Both sides must be verified to send money",
  "ui.transfer.open-required": "Money moves only inside an open conversation",
  "ui.transfer.state.proposed": "Waiting for acceptance",
  "ui.transfer.state.accepted": "Accepted",
  "ui.transfer.state.declined": "Declined",
  "ui.transfer.state.cancelled": "Cancelled",
  "ui.transfer.state.expired": "Expired",
  "ui.transfer.state.settled": "Settled",
  "ui.transfer.state.disputed": "In dispute",
  "ui.transfer.state.resolved": "Resolved",
  // SRS Addendum 001 (b53) — wallet surfaces (AMD-PAY-10..14).
  "ui.wallet.title": "Wallet",
  "ui.wallet.balance": "Balance",
  "ui.wallet.available": "Available",
  "ui.wallet.held": "Reserved for transfers",
  "ui.wallet.create": "Open your wallet",
  "ui.wallet.exists": "Your wallet is ready",
  "ui.wallet.kyc-required": "Verify your identity to open a wallet",
  "ui.wallet.status.active": "Active",
  "ui.wallet.status.frozen": "Frozen",
  "ui.wallet.status.closed": "Closed",
  "ui.wallet.entry.fund": "Funds added",
  "ui.wallet.entry.withdrawal": "Withdrawal",
  "ui.wallet.entry.transfer_out": "Transfer sent",
  "ui.wallet.entry.transfer_in": "Transfer received",
  "ui.wallet.entry.fee_charge": "Transfer fee",
  "ui.wallet.entry.fee_revenue": "Fee revenue",
  "ui.wallet.hold.pending": "Reserved",
  "ui.wallet.hold.posted": "Settled",
  "ui.wallet.hold.voided": "Released",
  // SRS Addendum 001 (b54) — the live wallet rail (AMD-PAY-15..20).
  "ui.wallet.fund": "Add money",
  "ui.wallet.fund.pending": "Funding arrives by bank transfer",
  "ui.wallet.withdraw": "Withdraw to bank",
  "ui.wallet.withdraw.insufficient": "Your available balance cannot cover this",
  "ui.wallet.withdraw.over-cap": "This amount exceeds a platform cap",
  "ui.wallet.withdraw.cancel": "Cancel withdrawal",
  "ui.wallet.rail-disabled": "Money movement is temporarily paused",
  "ui.wallet.withdrawal.requested": "Requested",
  "ui.wallet.withdrawal.processing": "On its way",
  "ui.wallet.withdrawal.paid": "Paid",
  "ui.wallet.withdrawal.failed": "Failed",
  "ui.wallet.withdrawal.cancelled": "Cancelled",
  // AMD-VERT-01..05: vertical feature flags — the onboarding/settings
  // toggle screen (client/src/presence/verticalOnboarding.ts).
  "ui.verticals.title": "Choose your experiences",
  "ui.verticals.subtitle": "Turn on what you want — you can change this any time in settings.",
  "ui.verticals.toggle.on": "On",
  "ui.verticals.toggle.off": "Off",
  "ui.verticals.locked": "Always on — this is the core of Presence",
  "ui.verticals.ineligible.kyc_required": "Available after identity verification",
  "ui.verticals.ineligible.underage": "Available to members 18 and over",
  "ui.verticals.disabled": "This experience is off — enable it in settings to use it",
  "ui.vertical.discovery.label": "Discovery",
  "ui.vertical.discovery.summary":
    "The proximity core: publish presence, scan, consent and matching.",
  "ui.vertical.venues.label": "Venues",
  "ui.vertical.venues.summary":
    "Venue social surfaces: rooms, tables, booking slots, announcements and check-in.",
  "ui.vertical.groups.label": "Groups",
  "ui.vertical.groups.summary":
    "Group tables and seat stakes — commit to a shared table with a refundable stake.",
  "ui.vertical.dating.label": "Dating",
  "ui.vertical.dating.summary":
    "Dating mode: an opt-in structured profile and preference-based matching.",
  "ui.vertical.marketplace.label": "Marketplace",
  "ui.vertical.marketplace.summary":
    "Structured listings and escrow-backed purchases between members.",
  "ui.vertical.services.label": "Services",
  "ui.vertical.services.summary":
    "Local services and errands: book a vetted provider with milestone escrow — value is committed up-front and released as work completes.",
  "ui.vertical.payments.label": "Payments",
  "ui.vertical.payments.summary": "Wallets and person-to-person transfers.",
  "ui.vertical.trust.label": "Trust",
  "ui.vertical.trust.summary":
    "Presence bonds, verified-met receipts, trust escrows and selective disclosure.",
  "ui.vertical.introductions.label": "Introductions",
  "ui.vertical.introductions.summary":
    "Host-mediated introductions between members who both accept.",
  "ui.vertical.serendipity.label": "Serendipity",
  "ui.vertical.serendipity.summary":
    "Serendipity windows: time-boxed openness to unplanned meets.",
  // AMD-VXT-01..03 (b71): the twelve expansion verticals.
  "ui.vertical.savings.label": "Savings",
  "ui.vertical.savings.summary":
    "Rotating savings circles (ajo/esusu): contribute on a schedule with people you trust, take the pot when your turn comes.",
  "ui.vertical.estates.label": "Estates",
  "ui.vertical.estates.summary":
    "Estate and compound management: service-charge dues, visitor passes, facility bookings and resident notices.",
  "ui.vertical.lending.label": "Lending",
  "ui.vertical.lending.summary":
    "Credit offers from licensed lenders: request an amount, see the terms before you accept, repay on schedule. 18+.",
  "ui.vertical.insurance.label": "Insurance",
  "ui.vertical.insurance.summary":
    "Micro-insurance covers: health, device, travel and asset protection from licensed underwriters. 18+.",
  "ui.vertical.events.label": "Events",
  "ui.vertical.events.summary":
    "Ticketed gatherings: discover events near you, buy a verified ticket with refund protection, check in at the door.",
  "ui.vertical.jobs.label": "Jobs",
  "ui.vertical.jobs.summary":
    "Gig and shift work: find verified work nearby, agree terms up-front, get paid through milestone escrow.",
  "ui.vertical.utilities.label": "Utilities",
  "ui.vertical.utilities.summary":
    "Bills and utilities: pay power, water, data and TV subscriptions from your wallet with receipted confirmation.",
  "ui.vertical.investments.label": "Investments",
  "ui.vertical.investments.summary":
    "Investment products from licensed providers — off by default: enable it explicitly to see offers. 18+.",
  "ui.vertical.logistics.label": "Logistics",
  "ui.vertical.logistics.summary":
    "Send and receive goods: delivery over marketplace escrow — the courier is paid when delivery confirms.",
  "ui.vertical.education.label": "Education",
  "ui.vertical.education.summary":
    "Learning: vetted tutors, short courses and exam prep, booked and paid by milestone.",
  "ui.vertical.health.label": "Health",
  "ui.vertical.health.summary":
    "Telemedicine access: a directory of vetted clinicians with appointment scheduling. The platform holds no medical records — what you tell a clinician stays with the clinician. 18+.",
  "ui.vertical.adult.label": "Adult",
  "ui.vertical.adult.summary":
    "Adult services adjacent to dating — off by default: enable it explicitly to see verified-adult providers. Strictly 18+.",
  // SRS Addendum 001 (b60) — barter swap surfaces (AMD-SWP).
  "ui.swaps.title": "Swap board",
  "ui.swaps.create": "Offer a swap",
  "ui.swaps.propose": "Propose a swap",
  "ui.swaps.accept": "Accept swap",
  "ui.swaps.decline": "Decline swap",
  "ui.swaps.cancel": "Withdraw proposal",
  "ui.swaps.confirm": "Confirm exchange",
  "ui.swaps.dispute": "Report a problem",
  "ui.swaps.stake-bond": "Stake swap bond",
  "ui.swaps.kyc-required": "Both sides must be verified to swap",
  "ui.swaps.bond-required": "Both swap bonds must be staked first",
  "ui.swaps.balance": "Cash balance one side adds",
  "ui.swaps.listing.state.listed": "Listed",
  "ui.swaps.listing.state.held": "In a proposal",
  "ui.swaps.listing.state.swapped": "Swapped",
  "ui.swaps.listing.state.removed": "Removed",
  "ui.swaps.agreement.state.proposed": "Waiting for an answer",
  "ui.swaps.agreement.state.accepted": "Exchange in progress",
  "ui.swaps.agreement.state.completed": "Swap completed",
  "ui.swaps.agreement.state.cancelled": "Cancelled",
  "ui.swaps.agreement.state.disputed": "In dispute",
  // SRS Addendum 001 (b61) — service booking surfaces (AMD-SVC).
  "ui.services.title": "Service bookings",
  "ui.services.book": "Book this service",
  "ui.services.start": "Start work",
  "ui.services.confirm-milestone": "Confirm milestone",
  "ui.services.dispute": "Report a problem",
  "ui.services.kyc-required": "Both sides must be verified to book",
  "ui.services.milestones": "Milestones",
  "ui.services.ghost-refund": "Unstarted bookings refund automatically after 7 days",
  "ui.services.booking.state.accepted": "Booked — waiting for the provider",
  "ui.services.booking.state.in_progress": "Work in progress",
  "ui.services.booking.state.completed": "Completed",
  "ui.services.booking.state.cancelled": "Cancelled",
  "ui.services.booking.state.disputed": "In dispute",
  // SRS Addendum 001 (b72) — rotating savings circles (AMD-SAV).
  "ui.savings.title": "Savings circles",
  "ui.savings.create": "Start a circle",
  "ui.savings.join": "Join this circle",
  "ui.savings.start": "Start the rotation",
  "ui.savings.contribute": "Pay this round",
  "ui.savings.settle": "Pay out the pot",
  "ui.savings.dispute": "Report a problem",
  "ui.savings.kyc-required": "You must be verified to join a circle",
  "ui.savings.pot": "Pot",
  "ui.savings.round": "Round",
  "ui.savings.ghost-cancel": "Circles that never fill cancel automatically after 7 days",
  "ui.savings.circle.state.open": "Open — members can join",
  "ui.savings.circle.state.active": "Running",
  "ui.savings.circle.state.completed": "Completed",
  "ui.savings.circle.state.cancelled": "Cancelled",
  "ui.savings.circle.state.disputed": "In dispute",
  // SRS Addendum 001 (b73) — estate and compound management (AMD-EST).
  "ui.estates.title": "Estates",
  "ui.estates.create": "Register an estate",
  "ui.estates.join": "Join this estate",
  "ui.estates.leave": "Leave this estate",
  "ui.estates.close": "Close the estate",
  "ui.estates.dues": "Dues",
  "ui.estates.dues.open-period": "Open a due period",
  "ui.estates.dues.pay": "Pay this due",
  "ui.estates.dues.collect": "Collect payments",
  "ui.estates.dues.dispute": "Dispute this payment",
  "ui.estates.passes": "Visitor passes",
  "ui.estates.passes.mint": "Mint a visitor pass",
  "ui.estates.passes.validate": "Validate a gate code",
  "ui.estates.passes.revoke": "Revoke this pass",
  "ui.estates.facilities": "Facilities",
  "ui.estates.facilities.book": "Book this facility",
  "ui.estates.notices": "Notices",
  "ui.estates.notices.post": "Post a notice",
  "ui.estates.kyc-required": "You must be verified to join an estate",
  "ui.estates.pass-once": "A gate code admits exactly once",
  "ui.estates.state.open": "Open — residents can join",
  "ui.estates.state.closed": "Closed",
  "ui.estates.payment.state.held": "Paid — held",
  "ui.estates.payment.state.settled": "Settled",
  "ui.estates.payment.state.refunded": "Refunded",
  "ui.estates.payment.state.disputed": "In dispute",
  "ui.estates.pass.state.active": "Active",
  "ui.estates.pass.state.used": "Used",
  "ui.estates.pass.state.revoked": "Revoked",
  "ui.estates.pass.state.expired": "Expired",
  "ui.estates.booking.state.booked": "Booked",
  "ui.estates.booking.state.cancelled": "Cancelled",
  "ui.estates.booking.state.completed": "Completed",
  // SRS Addendum 001 (b74) — member-to-member lending (AMD-LND).
  "ui.lending.title": "Lending",
  "ui.lending.request": "Request a loan",
  "ui.lending.open-requests": "Open requests",
  "ui.lending.my-requests": "My requests",
  "ui.lending.my-loans": "My loans",
  "ui.lending.fund": "Fund this request",
  "ui.lending.cancel": "Withdraw this request",
  "ui.lending.repay": "Repay this loan",
  "ui.lending.confirm": "Confirm repayment",
  "ui.lending.forgive": "Forgive this loan",
  "ui.lending.dispute": "Dispute this repayment",
  "ui.lending.kyc-required": "You must be verified to use lending",
  "ui.lending.adult-required": "Lending is for members 18 and over",
  "ui.lending.one-shot": "Repayment is one shot — principal plus interest",
  "ui.lending.state.open": "Open — awaiting a lender",
  "ui.lending.state.active": "Active — repayment due",
  "ui.lending.state.repaid": "Repaid",
  "ui.lending.state.defaulted": "Defaulted",
  "ui.lending.state.forgiven": "Forgiven",
  "ui.lending.state.expired": "Expired — unfunded",
  "ui.lending.state.cancelled": "Cancelled",
  "ui.lending.repayment.state.held": "Repaid — held",
  "ui.lending.repayment.state.settled": "Settled",
  "ui.lending.repayment.state.refunded": "Refunded",
  "ui.lending.repayment.state.disputed": "In dispute",
  // SRS Addendum 001 (b75) — member-to-member micro-cover (AMD-INS).
  "ui.insurance.title": "Insurance",
  "ui.insurance.request": "Request cover",
  "ui.insurance.open-requests": "Open requests",
  "ui.insurance.my-requests": "My requests",
  "ui.insurance.my-policies": "My policies",
  "ui.insurance.underwrite": "Underwrite this cover",
  "ui.insurance.cancel": "Withdraw this request",
  "ui.insurance.file-claim": "File a claim",
  "ui.insurance.accept": "Pay this claim",
  "ui.insurance.reject": "Decline this claim",
  "ui.insurance.dispute": "Dispute this rejection",
  "ui.insurance.kyc-required": "You must be verified to use insurance",
  "ui.insurance.adult-required": "Insurance is for members 18 and over",
  "ui.insurance.escrow": "The provider stakes the full cover — your premium is earned at underwriting",
  "ui.insurance.state.open": "Open — awaiting an underwriter",
  "ui.insurance.state.active": "Active — cover running",
  "ui.insurance.state.settled": "Settled — term ended",
  "ui.insurance.state.paid_out": "Paid out — claim paid",
  "ui.insurance.state.expired": "Expired — ununderwritten",
  "ui.insurance.state.cancelled": "Cancelled",
  "ui.insurance.claim.state.filed": "Filed — awaiting the provider",
  "ui.insurance.claim.state.accepted": "Accepted — paid",
  "ui.insurance.claim.state.rejected": "Rejected",
  "ui.insurance.claim.state.disputed": "In dispute",
  "ui.insurance.claim.state.paid": "Paid — resolved",
  "ui.insurance.claim.state.upheld": "Rejection upheld",
  "ui.insurance.category.health": "Health",
  "ui.insurance.category.device": "Device",
  "ui.insurance.category.travel": "Travel",
  "ui.insurance.category.asset": "Asset",
  "ui.insurance.category.event": "Event",
  "ui.insurance.category.other": "Other",
  // SRS Addendum 001 (b76) — ticketed gatherings (AMD-EVT).
  "ui.events.title": "Events",
  "ui.events.create": "List an event",
  "ui.events.open": "Open events",
  "ui.events.my-events": "My events",
  "ui.events.my-tickets": "My tickets",
  "ui.events.buy": "Buy a ticket",
  "ui.events.cancel": "Cancel this event",
  "ui.events.complete": "Complete this event",
  "ui.events.check-in": "Check in",
  "ui.events.dispute": "Dispute this ticket",
  "ui.events.kyc-required": "You must be verified to use events",
  "ui.events.escrow": "Your ticket price is held in escrow until the event completes",
  "ui.events.state.open": "Open — tickets on sale",
  "ui.events.state.completed": "Completed — paid out",
  "ui.events.state.cancelled": "Cancelled — refunded",
  "ui.events.ticket.state.held": "Held — escrowed",
  "ui.events.ticket.state.settled": "Settled — paid to the organizer",
  "ui.events.ticket.state.refunded": "Refunded",
  "ui.events.ticket.state.disputed": "In dispute",
  "ui.events.category.concert": "Concert",
  "ui.events.category.meetup": "Meetup",
  "ui.events.category.sports": "Sports",
  "ui.events.category.theatre": "Theatre",
  "ui.events.category.conference": "Conference",
  "ui.events.category.other": "Other",
  // SRS Addendum 001 (b77) — gig work surfaces (AMD-JOB).
  "ui.jobs.title": "Jobs",
  "ui.jobs.create": "Post a gig",
  "ui.jobs.open": "Open gigs",
  "ui.jobs.my-jobs": "My gigs",
  "ui.jobs.my-engagements": "My work",
  "ui.jobs.accept": "Accept this gig",
  "ui.jobs.cancel": "Cancel this gig",
  "ui.jobs.complete": "Complete this gig",
  "ui.jobs.mark-done": "Mark the work done",
  "ui.jobs.dispute": "Dispute this engagement",
  "ui.jobs.kyc-required": "You must be verified to use jobs",
  "ui.jobs.escrow": "The poster's pay is held in escrow until the gig completes",
  "ui.jobs.state.open": "Open — accepting workers",
  "ui.jobs.state.completed": "Completed — paid out",
  "ui.jobs.state.cancelled": "Cancelled — refunded",
  "ui.jobs.engagement.state.engaged": "Engaged — pay escrowed",
  "ui.jobs.engagement.state.paid": "Paid to the worker",
  "ui.jobs.engagement.state.refunded": "Refunded to the poster",
  "ui.jobs.engagement.state.disputed": "In dispute",
  "ui.jobs.category.delivery": "Delivery",
  "ui.jobs.category.errand": "Errand",
  "ui.jobs.category.tutoring": "Tutoring",
  "ui.jobs.category.repairs": "Repairs",
  "ui.jobs.category.cleaning": "Cleaning",
  "ui.jobs.category.other": "Other",
  // SRS Addendum 001 (b78) — bills and utilities surfaces (AMD-BIL).
  "ui.utilities.title": "Utilities",
  "ui.utilities.billers": "Billers",
  "ui.utilities.pay": "Pay this bill",
  "ui.utilities.my-payments": "My payments",
  "ui.utilities.cancel": "Cancel this payment",
  "ui.utilities.kyc-required": "You must be verified to use utilities",
  "ui.utilities.escrow": "The amount is held until the biller confirms",
  "ui.utilities.state.pending": "Pending — confirming with the biller",
  "ui.utilities.state.settled": "Paid — receipt ready",
  "ui.utilities.state.failed": "Failed — refunded",
  "ui.utilities.state.cancelled": "Cancelled — refunded",
  "ui.utilities.state.reversed": "Reversed — refunded",
  "ui.utilities.failure.biller_inactive": "The biller is unavailable",
  "ui.utilities.failure.account_ref_rejected": "The biller rejected the account",
  "ui.utilities.failure.settlement_timeout": "Confirmation took too long",
  "ui.utilities.category.power": "Power",
  "ui.utilities.category.water": "Water",
  "ui.utilities.category.data": "Data",
  "ui.utilities.category.tv": "TV",
  "ui.utilities.receipt": "Receipt",
  "ui.utilities.token": "Prepaid token",
  // SRS Addendum 001 (b79) — investments surfaces (AMD-INV).
  "ui.investments.title": "Investments",
  "ui.investments.products": "Products",
  "ui.investments.subscribe": "Subscribe",
  "ui.investments.my-positions": "My positions",
  "ui.investments.cancel": "Cancel this subscription",
  "ui.investments.opt-in-required": "Switch on investments in your settings to see offers",
  "ui.investments.kyc-required": "You must be verified to invest",
  "ui.investments.adult-required": "Investments are 18+",
  "ui.investments.declared-yield": "Declared yield — never guaranteed",
  "ui.investments.locked": "Locked to maturity — no early exit",
  "ui.investments.escrow": "The amount is held until the subscription confirms",
  "ui.investments.state.held": "Held — confirming the subscription",
  "ui.investments.state.active": "Active — locked to maturity",
  "ui.investments.state.paid": "Paid out — receipt ready",
  "ui.investments.state.failed": "Failed — refunded",
  "ui.investments.state.cancelled": "Cancelled — refunded",
  "ui.investments.state.reversed": "Reversed — returned",
  "ui.investments.failure.product_inactive": "The product is unavailable",
  "ui.investments.failure.confirmation_timeout": "Confirmation took too long",
  "ui.investments.category.money-market": "Money market",
  "ui.investments.category.fixed-income": "Fixed income",
  "ui.investments.category.agri": "Agri",
  "ui.investments.category.real-estate": "Real estate",
  "ui.investments.risk.low": "Low risk",
  "ui.investments.risk.moderate": "Moderate risk",
  "ui.investments.risk.high": "High risk",
  "ui.investments.receipt": "Receipt",
  // SRS Addendum 001 (b80) — education surfaces (AMD-EDU).
  "ui.education.title": "Education",
  "ui.education.create": "List a course",
  "ui.education.open": "Open courses",
  "ui.education.my-courses": "My courses",
  "ui.education.my-enrollments": "My enrollments",
  "ui.education.enroll": "Enroll",
  "ui.education.close": "Close this course",
  "ui.education.start": "Start delivery",
  "ui.education.confirm": "Confirm milestone",
  "ui.education.dispute": "Dispute this enrollment",
  "ui.education.kyc-required": "You must be verified to use education",
  "ui.education.escrow": "The full price is held in escrow and released milestone by milestone",
  "ui.education.state.open": "Open — enrolling",
  "ui.education.state.closed": "Closed — no new seats",
  "ui.education.enrollment.state.accepted": "Enrolled — waiting for the tutor",
  "ui.education.enrollment.state.in_progress": "In progress",
  "ui.education.enrollment.state.completed": "Completed",
  "ui.education.enrollment.state.cancelled": "Cancelled",
  "ui.education.enrollment.state.disputed": "In dispute",
  "ui.education.category.tutoring": "Tutoring",
  "ui.education.category.short_course": "Short course",
  "ui.education.category.exam_prep": "Exam prep",
  "ui.education.category.language": "Language",
  "ui.education.category.professional": "Professional",
  "ui.education.category.other": "Other",
  // SRS Addendum 001 (b81) — health surfaces (AMD-HEA-01..06).
  "ui.health.title": "Health",
  "ui.health.create": "List as a clinician",
  "ui.health.directory": "Find a clinician",
  "ui.health.my-listings": "My listings",
  "ui.health.my-appointments": "My appointments",
  "ui.health.book": "Book this slot",
  "ui.health.deactivate": "Stop taking bookings",
  "ui.health.confirm": "Confirm this booking",
  "ui.health.decline": "Decline this booking",
  "ui.health.complete": "Confirm the visit happened",
  "ui.health.dispute": "Dispute this appointment",
  "ui.health.kyc-required": "You must be verified to use health",
  "ui.health.adult-required": "Health is for members 18 and over",
  "ui.health.escrow": "The full fee is held in escrow and released when you confirm the visit",
  "ui.health.privacy": "A booking is just a time — no reason, no notes, nothing shared with matching",
  "ui.health.state.active": "Taking bookings",
  "ui.health.state.inactive": "Not taking bookings",
  "ui.health.appointment.state.requested": "Requested — waiting for the clinician",
  "ui.health.appointment.state.confirmed": "Confirmed",
  "ui.health.appointment.state.completed": "Completed",
  "ui.health.appointment.state.declined": "Declined — refunded",
  "ui.health.appointment.state.cancelled": "Cancelled — refunded",
  "ui.health.appointment.state.disputed": "In dispute",
  "ui.health.specialty.general_practice": "General practice",
  "ui.health.specialty.mental_health": "Mental health",
  "ui.health.specialty.sexual_health": "Sexual health",
  "ui.health.specialty.dermatology": "Dermatology",
  "ui.health.specialty.nutrition": "Nutrition",
  "ui.health.specialty.physiotherapy": "Physiotherapy",
  "ui.health.specialty.other": "Other",
  // SRS Addendum 001 (b82) — adult surfaces (AMD-ADT-01..06).
  "ui.adult.title": "Adult services",
  "ui.adult.create": "Create a listing",
  "ui.adult.directory": "Browse providers",
  "ui.adult.my-listings": "My listings",
  "ui.adult.my-sessions": "My sessions",
  "ui.adult.book": "Book this slot",
  "ui.adult.deactivate": "Stop taking bookings",
  "ui.adult.confirm": "Confirm this booking",
  "ui.adult.decline": "Decline this booking",
  "ui.adult.complete": "Confirm the session happened",
  "ui.adult.dispute": "Dispute this session",
  "ui.adult.kyc-required": "You must be verified to use adult services",
  "ui.adult.adult-required": "Adult services are for members 18 and over",
  "ui.adult.opt-in-required": "Turn on adult services in your settings to see this",
  "ui.adult.escrow": "The full rate is held in escrow and released when you confirm the session",
  "ui.adult.privacy": "A listing is a category, a rate and a duration; a booking is just a time — no free text anywhere",
  "ui.adult.state.active": "Taking bookings",
  "ui.adult.state.inactive": "Not taking bookings",
  "ui.adult.session.state.requested": "Requested — waiting for the provider",
  "ui.adult.session.state.confirmed": "Confirmed",
  "ui.adult.session.state.completed": "Completed",
  "ui.adult.session.state.declined": "Declined — refunded",
  "ui.adult.session.state.cancelled": "Cancelled — refunded",
  "ui.adult.session.state.disputed": "In dispute",
  "ui.adult.category.companionship": "Companionship",
  "ui.adult.category.massage_wellness": "Massage & wellness",
  "ui.adult.category.entertainment": "Entertainment",
  "ui.adult.category.other": "Other",
  // SRS Addendum 001 (b62) — stakeholder onboarding surfaces (AMD-ONB).
  "ui.onboarding.title": "Get set up",
  "ui.onboarding.step.age": "Confirm your age",
  "ui.onboarding.step.kyc": "Verify your identity",
  "ui.onboarding.step.avatar": "Pick your symbol",
  "ui.onboarding.step.verticals": "Choose what you want to use",
  "ui.onboarding.kyc.request": "Request verification",
  "ui.onboarding.kyc.under-review": "Verification is under review",
  "ui.onboarding.kyc.rejected": "Verification was declined — you can request a new review",
  "ui.onboarding.kyc.suspended": "Verification is suspended",
  "ui.onboarding.complete": "You're all set",
  "ui.onboarding.apply.venue": "Register your venue",
  "ui.onboarding.apply.provider": "Become a provider",
  "ui.onboarding.apply.statement": "Tell us what you run",
  "ui.onboarding.application.state.pending": "Under review",
  "ui.onboarding.application.state.approved": "Approved",
  "ui.onboarding.application.state.rejected": "Declined",
  "ui.onboarding.application.state.withdrawn": "Withdrawn",
  "ui.onboarding.withdraw": "Withdraw application",
  // SRS Addendum 001 (b63) — OpenKYC verification capture (AMD-KYC).
  "ui.kycCapture.title": "Verify your identity",
  "ui.kycCapture.intro": "A quick liveness check, then a photo of your credential",
  "ui.kycCapture.action.blink": "Blink",
  "ui.kycCapture.action.turn_left": "Turn your head left",
  "ui.kycCapture.action.turn_right": "Turn your head right",
  "ui.kycCapture.action.smile": "Smile",
  "ui.kycCapture.action.nod": "Nod",
  "ui.kycCapture.capture": "Hold your credential in view",
  "ui.kycCapture.uploading": "Checking…",
  "ui.kycCapture.verified": "You're verified",
  "ui.kycCapture.rejected": "We couldn't verify you — you can try again",
  "ui.kycCapture.review": "Almost there — a reviewer will finish this shortly",
  "ui.kycCapture.expired": "The session expired — start again",
  // AMD-NET: connectivity surfaces (b65) — banner, outbox badge, staleness.
  "ui.connectivity.offline": "You're offline — actions will send when you're back",
  "ui.connectivity.degraded": "Connection is slow — some features are reduced",
  "ui.connectivity.outboxPending": "{count} action(s) waiting to send",
  "ui.connectivity.staleCopy": "Last updated {time}",
  "ui.connectivity.poisonPrompt": "Some actions couldn't be sent — review and try again",
};

/** A locale pack: pure data. Adding one never touches code. */
export interface LocaleBundle {
  readonly tag: string;
  readonly copy: Readonly<Record<string, string>>;
}

/** True when the tag is a well-formed BCP-47-lite locale tag. */
export function isValidLocaleTag(tag: unknown): boolean {
  return typeof tag === "string" && LOCALE_TAG_PATTERN.test(tag);
}

/**
 * Resolve one copy key through a locale bundle with the English floor.
 *
 * Order: a valid bundle's own translation (non-empty string) → the
 * English baseline. An unknown key — one absent from the baseline —
 * resolves to null: a missing translation degrades to English, but a
 * key the registry does not own is a defect and renders nothing.
 */
export function resolveCopy(
  bundle: LocaleBundle | null | undefined,
  key: string,
): string | null {
  const baseline = Object.prototype.hasOwnProperty.call(ENGLISH_COPY, key)
    ? ENGLISH_COPY[key]
    : undefined;
  if (baseline === undefined) return null;
  if (
    bundle !== null &&
    bundle !== undefined &&
    isValidLocaleTag(bundle.tag) &&
    bundle.copy !== null &&
    typeof bundle.copy === "object"
  ) {
    const translated = bundle.copy[key];
    if (typeof translated === "string" && translated.trim() !== "") {
      return translated;
    }
  }
  return baseline;
}

/** Coverage report for one locale against the English baseline. */
export interface LocaleCoverage {
  readonly tag: string;
  readonly total: number;
  readonly translated: number;
  readonly missing: readonly string[];
}

/**
 * Measure a locale against the baseline: which keys it translates and
 * which it is missing. The two post-launch packs are launch-ready only
 * at full coverage — partial packs ship only with the English floor
 * doing the honest fallback, never silently.
 */
export function localeCoverage(bundle: LocaleBundle): LocaleCoverage {
  const keys = Object.keys(ENGLISH_COPY);
  const missing = keys.filter((key) => {
    const translated = bundle.copy[key];
    return !(typeof translated === "string" && translated.trim() !== "");
  });
  return {
    tag: bundle.tag,
    total: keys.length,
    translated: keys.length - missing.length,
    missing,
  };
}

/** A locale is launch-ready only at full coverage of the baseline. */
export function localeIsLaunchReady(bundle: LocaleBundle): boolean {
  if (!isValidLocaleTag(bundle.tag)) return false;
  return localeCoverage(bundle).missing.length === 0;
}

/**
 * The NFR-27 contract as an executable check:
 *
 *  - the launch locale is English;
 *  - the baseline has no empty strings;
 *  - the commitment constants are pinned (two locales, three months);
 *  - adding a locale is data-only — a synthetic bundle constructed at
 *    runtime resolves its override with zero code change;
 *  - a partial bundle falls back to English on its missing keys;
 *  - an unknown key fails closed to null;
 *  - a malformed bundle or tag is treated as English, never as an error.
 */
export function copyHonoursNfr27(): boolean {
  if (LAUNCH_LOCALE !== "en") return false;
  if (ADDITIONAL_LOCALES_COMMITTED !== 2 || ADDITIONAL_LOCALES_WINDOW_MONTHS !== 3) {
    return false;
  }
  if (!isValidLocaleTag(LAUNCH_LOCALE)) return false;
  const keys = Object.keys(ENGLISH_COPY);
  if (keys.length === 0) return false;
  if (keys.some((key) => ENGLISH_COPY[key].trim() === "")) return false;

  // Data-only locale addition: construct a pack at runtime and resolve
  // through it. No code path changed — this IS the "without code
  // changes" proof.
  const synthetic: LocaleBundle = {
    tag: "yo",
    copy: { "app.title": "Iwalaye" },
  };
  if (resolveCopy(synthetic, "app.title") !== "Iwalaye") return false;

  // Partial bundle: missing keys fall back to the English floor.
  if (resolveCopy(synthetic, "app.subtitle") !== ENGLISH_COPY["app.subtitle"]) {
    return false;
  }

  // Unknown key fails closed.
  if (resolveCopy(synthetic, "no.such.key") !== null) return false;
  if (resolveCopy(null, "no.such.key") !== null) return false;

  // Garbage bundles and tags resolve as English, never throw.
  const malformed = { tag: "EN!!", copy: { "app.title": "Forged" } };
  if (resolveCopy(malformed, "app.title") !== ENGLISH_COPY["app.title"]) {
    return false;
  }
  if (resolveCopy(undefined, "app.title") !== ENGLISH_COPY["app.title"]) {
    return false;
  }
  if (
    resolveCopy(
      { tag: "en", copy: { "app.title": "" } },
      "app.title",
    ) !== ENGLISH_COPY["app.title"]
  ) {
    return false;
  }

  // Readiness: the synthetic partial pack is not launch-ready; a full
  // pack is.
  if (localeIsLaunchReady(synthetic)) return false;
  const full: LocaleBundle = {
    tag: "fr",
    copy: Object.fromEntries(keys.map((key) => [key, ENGLISH_COPY[key]])),
  };
  return localeIsLaunchReady(full);
}
