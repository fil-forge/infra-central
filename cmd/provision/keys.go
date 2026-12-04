package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"

	"github.com/fil-forge/infra-central/internal/secretstore"
)

// keySpec names one key that lives in Secrets Manager, and the public record
// in SSM that a copy of it must agree with.
type keySpec struct {
	service string
	name    string

	// publicName is the SSM String holding the key's public half, such as
	// identity.did or signing-key.address.
	publicName string
	// derive computes that public half from the private value.
	derive func(value string) (string, error)

	// legacyNames are the SSM SecureStrings this key replaces, the key itself
	// first. Every one of them is deleted once the key is safely in Secrets
	// Manager.
	legacyNames []string

	// formerName is the name the key had in Secrets Manager before it was
	// renamed, or empty. formerPublicName is the SSM String that published
	// its public half under that name.
	formerName       string
	formerPublicName string
}

// recordedPublicName is the SSM String a copy out of SSM is checked against. A
// key that was renamed after it left SSM is recorded there under its former
// name.
func (spec keySpec) recordedPublicName() string {
	if spec.formerName != "" {
		return spec.formerPublicName
	}
	return spec.publicName
}

// legacyStore is the part of ssmstore.Store the move out of SSM needs.
type legacyStore interface {
	LookupSecret(ctx context.Context, service, name string) (string, bool, error)
	LookupPublic(ctx context.Context, service, name string) (string, bool, error)
	Delete(ctx context.Context, service string, names ...string) ([]string, error)
}

// keyStore is the part of secretstore.Store the move out of SSM needs.
type keyStore interface {
	Lookup(ctx context.Context, service, name string) (secretstore.Secret, bool, error)
	Create(ctx context.Context, service, name, value string) (secretstore.Secret, bool, error)
}

// ensureKey returns the key held in Secrets Manager, minting it only when it
// exists nowhere, and reports whether this call minted it and whether SSM still
// holds copies to delete.
//
// Stages seeded before the keys moved still hold them as SSM SecureStrings.
// Such a key is copied into Secrets Manager and checked against its public
// record. A copied key is not reported as minted: its DID or address is
// unchanged, and so are the proofs it signed.
//
// The SSM copies are left in place. Until the apps root applies, ECS still reads
// them, and the apps apply runs only if the platform apply succeeds, so the
// caller deletes them with deleteMovedKeys once the rest of the seed phase has
// succeeded.
//
// A key renamed in Secrets Manager is copied from its former name first, see
// copyRenamedKey.
//
// The key's value never reaches a log line or an error message.
func ensureKey(ctx context.Context, keys keyStore, legacy legacyStore, spec keySpec, generate func() (string, error)) (secret secretstore.Secret, created, moved bool, err error) {
	secretName := spec.service + "/" + spec.name

	secret, found, err := keys.Lookup(ctx, spec.service, spec.name)
	if err != nil {
		return secretstore.Secret{}, false, false, err
	}
	if spec.formerName != "" {
		secret, found, err = copyRenamedKey(ctx, keys, legacy, spec, secret, found)
		if err != nil {
			return secretstore.Secret{}, false, false, err
		}
	}
	legacyValue, legacyFound, err := legacy.LookupSecret(ctx, spec.service, spec.legacyNames[0])
	if err != nil {
		return secretstore.Secret{}, false, false, err
	}

	switch {
	case found && legacyFound:
		// An earlier run copied the key and stopped before deleting the
		// parameter. Deleting is safe only if the two still agree.
		if secret.Value != legacyValue {
			return secretstore.Secret{}, false, false, fmt.Errorf(
				"%s differs between Secrets Manager and SSM; refusing to delete either, resolve it by hand", secretName)
		}
		return secret, false, true, nil

	case found:
		return secret, false, false, nil

	case legacyFound:
		if err := checkPublicRecord(ctx, legacy, spec, spec.recordedPublicName(), legacyValue); err != nil {
			return secretstore.Secret{}, false, false, err
		}
		slog.Info("copying key from SSM to Secrets Manager", "key", secretName)
		secret, _, err = keys.Create(ctx, spec.service, spec.name, legacyValue)
		if err != nil {
			return secretstore.Secret{}, false, false, err
		}
		if secret.Value != legacyValue {
			return secretstore.Secret{}, false, false, fmt.Errorf(
				"%s was created concurrently with a different value; refusing to delete the SSM copy", secretName)
		}
		return secret, false, true, nil

	default:
		value, err := generate()
		if err != nil {
			return secretstore.Secret{}, false, false, fmt.Errorf("generate %s: %w", secretName, err)
		}
		secret, created, err := keys.Create(ctx, spec.service, spec.name, value)
		return secret, created, false, err
	}
}

// copyRenamedKey copies a key stored under its former name to its current
// name, after checking it against the address or DID published under the
// former name. A copied key is reported as found, so ensureKey neither mints
// a replacement nor reports it as minted.
//
// The former secret is left in place. ECS reads it until the apps root
// applies, and the provision Lambda may not delete secrets, so the operator
// deletes it by hand. Until then every run checks that both names still hold
// the same key. A former secret pending deletion is skipped where the key
// exists under its current name, and fails the run where it does not, so
// that no new key is minted in its place.
func copyRenamedKey(ctx context.Context, keys keyStore, legacy legacyStore, spec keySpec, current secretstore.Secret, currentFound bool) (secretstore.Secret, bool, error) {
	secretName := spec.service + "/" + spec.name
	formerSecretName := spec.service + "/" + spec.formerName

	former, formerFound, err := keys.Lookup(ctx, spec.service, spec.formerName)
	if currentFound && errors.Is(err, secretstore.ErrPendingDeletion) {
		// The operator deleted the former secret once the rename was done.
		// It cannot be read during its recovery window, and needs no check.
		return current, true, nil
	}
	if err != nil {
		return secretstore.Secret{}, false, err
	}

	switch {
	case !formerFound:
		return current, currentFound, nil

	case currentFound:
		if current.Value != former.Value {
			return secretstore.Secret{}, false, fmt.Errorf(
				"%s and %s hold different keys; refusing to use either, resolve it by hand", secretName, formerSecretName)
		}
		return current, true, nil

	default:
		if err := checkPublicRecord(ctx, legacy, spec, spec.formerPublicName, former.Value); err != nil {
			return secretstore.Secret{}, false, err
		}
		slog.Info("copying renamed key", "from", formerSecretName, "to", secretName)
		copied, _, err := keys.Create(ctx, spec.service, spec.name, former.Value)
		if err != nil {
			return secretstore.Secret{}, false, err
		}
		if copied.Value != former.Value {
			return secretstore.Secret{}, false, fmt.Errorf(
				"%s was created concurrently with a key different from %s", secretName, formerSecretName)
		}
		return copied, true, nil
	}
}

// deleteMovedKeys deletes the SSM copies of keys ensureKey moved to Secrets
// Manager. A failure part-way leaves the rest in place, and the next seed run
// finds them beside their secrets and deletes them then.
func deleteMovedKeys(ctx context.Context, legacy legacyStore, moved []keySpec) error {
	for _, spec := range moved {
		slog.Info("deleting key parameters moved to Secrets Manager", "key", spec.service+"/"+spec.name)
		if _, err := legacy.Delete(ctx, spec.service, spec.legacyNames...); err != nil {
			return err
		}
	}
	return nil
}

// checkPublicRecord refuses a copy whose DID or address differs from the one
// SSM has published as publicName, or that has no published record to compare
// with.
func checkPublicRecord(ctx context.Context, legacy legacyStore, spec keySpec, publicName, value string) error {
	secretName := spec.service + "/" + spec.name

	recorded, found, err := legacy.LookupPublic(ctx, spec.service, publicName)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("%s has no %s record to check the copy against; refusing to move it",
			secretName, publicName)
	}

	derived, err := spec.derive(value)
	if err != nil {
		return fmt.Errorf("derive the public half of %s: %w", secretName, err)
	}
	if derived != recorded {
		return fmt.Errorf("%s derives %s, but %s records %s; refusing to move it",
			secretName, derived, publicName, recorded)
	}
	return nil
}
