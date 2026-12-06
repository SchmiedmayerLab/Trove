// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { z } from "zod";

export const recordingFormatSystem =
  "https://grovealliance.org/fhir/mobile/CodeSystem/grove-payload-format";

/**
 * Download representations of the Grove payload-format registry entries the server stores and serves; this does not
 * admit collection. A source file, the format of a clinical record's attachment, states the media type its source
 * declared and is checked against the registry's pattern instead.
 */
export const recordingMediaTypes = {
  "ambient-light-samples": ["text/csv"],
  "ambient-pressure-samples": ["text/csv"],
  "beat-interval-series": ["text/csv"],
  "cda-document": ["application/hl7-cda+xml"],
  "device-motion-samples": ["text/csv"],
  "headphone-settings-samples": ["text/csv"],
  "heart-rate-samples": ["text/csv"],
  "location-track-samples": ["text/csv"],
  "native-recording-json": ["application/json"],
  "odometer-samples": ["text/csv"],
  "pedometer-samples": ["text/csv"],
  "photoplethysmogram-samples": ["application/octet-stream"],
  "provider-issued-fhir-json": [
    "application/fhir+json; fhirVersion=1.0",
    "application/fhir+json; fhirVersion=4.0",
  ],
  "provider-response-json": ["application/json"],
  "sensor-sample-collection-bundle": ["application/fhir+json"],
  "triaxial-acceleration-samples": ["text/csv"],
  "triaxial-rotation-samples": ["text/csv"],
  "wrist-temperature-samples": ["text/csv"],
} as const;

/** One lowercase media type name: a type, a subtype or a parameter name of the registry's `source-file` pattern. */
const mediaToken = /^[a-z0-9][a-z0-9!#$&^_.+-]{0,126}$/;
const mediaParameterValue = /^(?:[^\s";]+|"[^"]*")$/;

/** The registry's `source-file` media type pattern: lowercase names, with optional parameters. */
const isSourceFileMediaType = (contentType: string): boolean => {
  const [base, ...parameters] = contentType.split("; ");
  const names = base.split("/");
  return (
    names.length === 2 &&
    names.every((name) => mediaToken.test(name)) &&
    parameters.every((parameter) => {
      const separator = parameter.indexOf("=");
      return (
        separator > 0 &&
        mediaToken.test(parameter.slice(0, separator)) &&
        mediaParameterValue.test(parameter.slice(separator + 1))
      );
    })
  );
};

export const sourceFileFormat = "source-file";

const fixedFormats = Object.keys(recordingMediaTypes) as Array<
  keyof typeof recordingMediaTypes
>;
export const recordingFormatSchema = z.enum([
  sourceFileFormat,
  ...fixedFormats,
] as const);
export type RecordingFormat =
  keyof typeof recordingMediaTypes | typeof sourceFileFormat;

/** One header-safe media type the server could state; its pairing with a format is checked separately. */
export const recordingContentTypeSchema = z
  .string()
  .min(3)
  .max(256)
  .regex(/^[\x20-\x7e]+$/);
export type RecordingContentType = z.infer<typeof recordingContentTypeSchema>;

export const recordingMediaMatchesFormat = (
  format: RecordingFormat,
  contentType: string,
): boolean =>
  format === sourceFileFormat ?
    contentType.length <= 256 &&
    /^[\x20-\x7e]+$/.test(contentType) &&
    isSourceFileMediaType(contentType)
  : (recordingMediaTypes[format] as readonly string[]).includes(contentType);

const sourceFileExtensions: Record<string, string> = {
  "application/pdf": ".pdf",
  "image/jpeg": ".jpg",
  "image/png": ".png",
  "text/plain": ".txt",
};

/** Stable safe suffixes; neither the provider's document title nor a response filename becomes a local path. */
export const recordingFileExtension = (
  contentType: RecordingContentType,
): string => {
  const base = contentType.split(";")[0];
  switch (base) {
    case "text/csv":
      return ".csv";
    case "application/hl7-cda+xml":
      return ".xml";
    case "application/json":
    case "application/fhir+json":
      return ".json";
    default:
      return sourceFileExtensions[base] ?? ".bin";
  }
};

/** Version parameters are significant. Only an optional UTF-8 charset may supplement the declared representation. */
export const recordingResponseMediaMatches = (
  actual: string | null,
  expected: RecordingContentType,
): boolean => {
  if (!actual || actual.length > 256) return false;
  const normalize = (value: string): string | undefined => {
    const [base, ...parameters] = value.split(";").map((part) => part.trim());
    const found = new Map<string, string>();
    for (const parameter of parameters) {
      const match = /^([a-zA-Z]+)=("?)([^"\s;]+)\2$/.exec(parameter);
      if (!match) return undefined;
      const key = match[1].toLowerCase();
      if (found.has(key) || !["charset", "fhirversion"].includes(key))
        return undefined;
      found.set(key, match[3]);
    }
    const charset = found.get("charset");
    if (charset !== undefined && charset.toLowerCase() !== "utf-8")
      return undefined;
    const version = found.get("fhirversion");
    return (
      base.toLowerCase() +
      (version === undefined ? "" : `;fhirversion=${version}`)
    );
  };
  const normalized = normalize(actual);
  return normalized !== undefined && normalized === normalize(expected);
};

/** The OpenAPI simple header representation is URI-component encoded; decode exactly once before validating media. */
export const recordingOriginalMediaHeaderMatches = (
  header: string | null,
  expected: RecordingContentType,
): boolean => {
  if (!header || header.length > 768) return false;
  try {
    const decoded = decodeURIComponent(header);
    if (!/^[\x20-\x7e]+$/.test(decoded)) return false;
    // A source file's media type is stated exactly as its source declared it, parameters included.
    if (decoded === expected) return true;
    return recordingResponseMediaMatches(decoded, expected);
  } catch {
    return false;
  }
};
