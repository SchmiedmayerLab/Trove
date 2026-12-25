# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Samples captured from the development environment on 2026-12-23, so that no fixture derives from the code it tests.

The bucket, the revision, the digests and the patch text are replaced, and one of the site patches stands for all.
"""

# `object.value` of kubernetes_manifest.root in the OpenTofu state, written by hashicorp/kubernetes 3.6.0.
STORED_ROOT = {"apiVersion": "argoproj.io/v1alpha1", "kind": "Application", "metadata": {"annotations": None, "creationTimestamp": None,
    "deletionGracePeriodSeconds": None, "deletionTimestamp": None, "finalizers": None, "generateName": None, "generation":
    None, "labels": None, "managedFields": None, "name": "root-aws", "namespace": "argocd", "ownerReferences": None,
    "resourceVersion": None, "selfLink": None, "uid": None}, "operation": {"info": None, "initiatedBy": {"automated": None,
    "username": None}, "retry": {"backoff": {"duration": None, "factor": None, "maxDuration": None}, "limit": None,
    "refresh": None}, "sync": {"autoHealAttemptsCount": None, "dryRun": None, "manifests": None, "prune": None, "resources":
    None, "revision": None, "revisions": None, "source": {"chart": None, "directory": {"disableExtensionFilter": None,
    "exclude": None, "include": None, "jsonnet": {"extVars": None, "libs": None, "tlas": None}, "recurse": None}, "helm":
    {"apiVersions": None, "fileParameters": None, "ignoreMissingValueFiles": None, "kubeVersion": None, "namespace": None,
    "parameters": None, "passCredentials": None, "releaseName": None, "skipCrds": None, "skipSchemaValidation": None,
    "skipTests": None, "valueFiles": None, "values": None, "valuesObject": None, "version": None}, "kustomize":
    {"apiVersions": None, "commonAnnotations": None, "commonAnnotationsEnvsubst": None, "commonLabels": None, "components":
    None, "forceCommonAnnotations": None, "forceCommonLabels": None, "ignoreMissingComponents": None, "images": None,
    "kubeVersion": None, "labelIncludeTemplates": None, "labelWithoutSelector": None, "namePrefix": None, "nameSuffix":
    None, "namespace": None, "patches": None, "replicas": None, "version": None}, "name": None, "path": None, "plugin":
    {"env": None, "name": None, "parameters": None}, "ref": None, "repoURL": None, "tagPrefix": None, "targetRevision":
    None}, "sources": None, "syncOptions": None, "syncStrategy": {"apply": {"force": None}, "hook": {"force": None}}}},
    "spec": {"destination": {"name": None, "namespace": "argocd", "server": "https://kubernetes.default.svc"},
    "ignoreDifferences": None, "info": None, "project": "trove", "revisionHistoryLimit": None, "source": {"chart": None,
    "directory": {"disableExtensionFilter": None, "exclude": None, "include": None, "jsonnet": {"extVars": None, "libs":
    None, "tlas": None}, "recurse": None}, "helm": {"apiVersions": None, "fileParameters": None, "ignoreMissingValueFiles":
    None, "kubeVersion": None, "namespace": None, "parameters": None, "passCredentials": None, "releaseName": None,
    "skipCrds": None, "skipSchemaValidation": None, "skipTests": None, "valueFiles": None, "values": None, "valuesObject":
    None, "version": None}, "kustomize": {"apiVersions": None, "commonAnnotations":
    {"troveplatform.org/document-extractor-digest":
    "sha256:0000000000000000000000000000000000000000000000000000000000000000", "troveplatform.org/fhir-validator-digest":
    "sha256:0000000000000000000000000000000000000000000000000000000000000000", "troveplatform.org/fhir-validator-identity":
    "sha256:0000000000000000000000000000000000000000000000000000000000000000", "troveplatform.org/revision":
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "troveplatform.org/server-digest":
    "sha256:0000000000000000000000000000000000000000000000000000000000000000", "troveplatform.org/web-digest":
    "sha256:0000000000000000000000000000000000000000000000000000000000000000"}, "commonAnnotationsEnvsubst": None,
    "commonLabels": None, "components": None, "forceCommonAnnotations": True, "forceCommonLabels": None,
    "ignoreMissingComponents": None, "images": None, "kubeVersion": None, "labelIncludeTemplates": None,
    "labelWithoutSelector": None, "namePrefix": None, "nameSuffix": None, "namespace": None, "patches": [{"options": None,
    "patch": "site patch", "path": None, "target": {"annotationSelector": None, "group": None, "kind": "Application",
    "labelSelector": None, "name": "infrastructure", "namespace": None, "version": None}}], "replicas": None, "version":
    None}, "name": None, "path": "TroveInfrastructure/argocd-apps/aws", "plugin": {"env": None, "name": None, "parameters":
    None}, "ref": None, "repoURL": "https://github.com/SchmiedmayerLab/Trove.git", "tagPrefix": None, "targetRevision":
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}, "sourceHydrator": {"drySource": {"directory": {"disableExtensionFilter":
    None, "exclude": None, "include": None, "jsonnet": {"extVars": None, "libs": None, "tlas": None}, "recurse": None},
    "helm": {"apiVersions": None, "fileParameters": None, "ignoreMissingValueFiles": None, "kubeVersion": None, "namespace":
    None, "parameters": None, "passCredentials": None, "releaseName": None, "skipCrds": None, "skipSchemaValidation": None,
    "skipTests": None, "valueFiles": None, "values": None, "valuesObject": None, "version": None}, "kustomize":
    {"apiVersions": None, "commonAnnotations": None, "commonAnnotationsEnvsubst": None, "commonLabels": None, "components":
    None, "forceCommonAnnotations": None, "forceCommonLabels": None, "ignoreMissingComponents": None, "images": None,
    "kubeVersion": None, "labelIncludeTemplates": None, "labelWithoutSelector": None, "namePrefix": None, "nameSuffix":
    None, "namespace": None, "patches": None, "replicas": None, "version": None}, "path": None, "plugin": {"env": None,
    "name": None, "parameters": None}, "repoURL": None, "targetRevision": None}, "hydrateTo": {"targetBranch": None},
    "syncSource": {"path": None, "repoURL": None, "targetBranch": None}}, "sources": None, "syncPolicy": {"automated":
    {"allowEmpty": None, "enabled": None, "prune": True, "selfHeal": True}, "managedNamespaceMetadata": {"annotations":
    None, "labels": None}, "retry": {"backoff": {"duration": "10s", "factor": 2, "maxDuration": "3m"}, "limit": 5,
    "refresh": None}, "syncOptions": ["ServerSideApply=true"]}}}

# `spec.plugins` of the Cluster trove-db, from the Kubernetes API with CloudNativePG 1.30.1.
CLUSTER_PLUGINS = [{"enabled": True, "isWALArchiver": True, "name": "barman-cloud.cloudnative-pg.io", "parameters": {"barmanObjectName":
    "trove-backup"}}]

# `spec` of the ObjectStore trove-backup, from the Kubernetes API with Barman Cloud plugin 0.16.0. This revision of the
# environment sets no retentionPolicy.
OBJECT_STORE = {"configuration": {"data": {"compression": "gzip"}, "destinationPath": "s3://example/databases", "s3Credentials":
    {"inheritFromIAMRole": True}, "wal": {"compression": "gzip"}}, "instanceSidecarConfiguration": {"logLevel": "info",
    "resources": {"limits": {"cpu": "500m", "memory": "512Mi"}, "requests": {"cpu": "10m", "memory": "64Mi"}},
    "retentionPolicyIntervalSeconds": 1800}}
