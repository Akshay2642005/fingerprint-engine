/**
 * Fingerprint Engine — Browser SDK type definitions (D14).
 *
 * The browser never computes a fingerprint: it collects signals, packages
 * them (package.ts), and ships the package to the ingress (transport.ts).
 * The canonical digest is produced server-side by the fingerprint workers.
 */

import type { FeatureID, FeatureType } from "./generated/tables.js";

/** Raw value carried by a collected signal, shaped by its FeatureType. */
export type SignalValue =
	| boolean
	| number
	| string
	| Uint8Array
	| string[]
	| number[];

/** One collected signal: feature id, declared type, and value. */
export interface Signal {
	id: FeatureID;
	type: FeatureType;
	value: SignalValue;
}

/** Options for the SignalPackage v2 serializer (DESIGN §5.1 / §9.4.4). */
export interface SignalPackageOptions {
	/** SDK version string (injected at build time). */
	sdkVersion: string;
	/** Client-provided collection timestamp (ms epoch) — the engine never clocks. */
	collectedAt: number;
	/** 16 bytes of replay-identity randomness for correlation. */
	packageId: Uint8Array;
}

/** Which signal groups to collect. All default to enabled. */
export interface CollectOptions {
	enableCanvas?: boolean;
	enableWebGL?: boolean;
	enableAudio?: boolean;
	enableFonts?: boolean;
	enableBattery?: boolean;
	enableMedia?: boolean;
	enableSpeech?: boolean;
	enableInput?: boolean;
	enablePermissions?: boolean;
}

/**
 * Result of packageSignals() — a collected, serialized SignalPackage that has
 * not been sent. `CollectResult` extends this with the transport outcome.
 */
export interface PackageResult {
	/** Replay-identity bytes used as the package correlation id. */
	packageId: Uint8Array;
	/** The serialized SignalPackage v2 body (exact bytes that would be POSTed). */
	bytes: Uint8Array;
	/** Hex of `bytes`. */
	hex: string;
	/** Number of signals in the package. */
	signalCount: number;
}

/** Result of a collect() — the package that was shipped to the ingress. */
export interface CollectResult extends PackageResult {
	/** Whether the ingress accepted the package (HTTP 2xx). */
	sent: boolean;
	/** HTTP status from the ingress (0 when the request never completed). */
	status?: number;
	/** Server-computed reply, when the ingress relayed a worker frame. */
	reply?: WorkerReply;
	/**
	 * Transport detail when `sent` is false (network error or thrown fetch), or
	 * when the reply body could not be read after an accepted POST. Absent on a
	 * clean exchange; HTTP failures are reported via `status` (and `reply`, when
	 * the ingress relayed a worker error frame) instead — this function does not
	 * throw.
	 */
	error?: string;
}

/** Worker reply relayed by the ingress (FPKG fingerprint_result payload). */
export interface WorkerReply {
	/** Engine status byte: 0 = ok, nonzero = engine Status enum value. */
	status: number;
	/**
	 * Full digest hex (status = 0 only). Covers every collected feature, so it
	 * changes with viewport geometry — do not use it as an identity key.
	 */
	digestHex?: string;
	/** Schema version of the computed package (status = 0 only). */
	schemaVersion?: number;
	/** Feature count used by the worker (status = 0 only). */
	featureCount?: number;
	/**
	 * Stable core digest hex (status = 0, v2 reply only). Covers the frozen core
	 * subset, which excludes viewport/window geometry, so two captures of the
	 * same machine keep the same value across resize, fullscreen, minimize and
	 * rotation. This is the identity key.
	 */
	coreDigestHex?: string;
	/** Number of core features that fed `coreDigestHex` (v2 reply only). */
	coreFeatureCount?: number;
	/** Version of the frozen core subset (v2 reply only). */
	coreVersion?: number;
}

/** Result of one POST to the ingress. */
export interface SendResult {
	ok: boolean;
	status: number;
	reply?: WorkerReply;
	error?: string;
}

/** SDK runtime configuration. */
export interface SdkConfig {
	/** Ingress URL the SDK POSTs SignalPackages to (default: generated). */
	ingressUrl: string;
	/** Fraud-platform WebSocket URL for session.blocked push (optional). */
	wsUrl?: string;
	/** Session id used to correlate decisions (optional). */
	sessionId?: string;
}

/** Last-known decision for a session (D17 — UX gate; app enforces). */
export interface BlockDecision {
	blocked: boolean;
	/** Machine-readable reason, when provided by the platform. */
	reason?: string;
	/** Block expiry (ms epoch), when provided. */
	expiresAt?: number;
}
