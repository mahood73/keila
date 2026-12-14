#!/usr/bin/env python3
"""Regression checks for immutable candidate publication and supported CI events."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


publisher = load('publish-image')
promoter = load('promote-release')
SOURCE = 'a' * 40
CONFIG = 'sha256:' + 'b' * 64
RAW = json.dumps({'config': {'digest': CONFIG}}).encode()
CANDIDATE = f'sha-{SOURCE}-run-123-2'
CANONICAL = f'sha-{SOURCE}'


class FakeRegistry:
    def __init__(self, canonical=None, candidate=None):
        self.canonical = canonical
        self.candidate = candidate

    def manifest(self, ref, missing_ok=False):
        if ref == CANDIDATE:
            return self.candidate
        if ref == CANONICAL:
            return self.canonical
        raise AssertionError(ref)


class ReleasesTest(unittest.TestCase):
    def publish(self, registry):
        def run(args, **kwargs):
            if args[:2] == ['docker', 'push']:
                registry.candidate = RAW
            if args[:4] == ['docker', 'buildx', 'imagetools', 'create']:
                registry.canonical = RAW
        with patch.object(publisher.subprocess, 'run', side_effect=run) as commands, patch.object(publisher.subprocess, 'check_output', return_value=CONFIG + '\n'):
            tag, digest = publisher.publish(SOURCE, '123', '2', registry)
        self.assertEqual(tag, CANDIDATE)
        self.assertTrue(digest.startswith('sha256:'))
        return commands.call_args_list

    def test_same_source_rebuild_preserves_old_sha(self):
        registry = FakeRegistry(canonical=b'previous artifact')
        calls = self.publish(registry)
        self.assertEqual(registry.canonical, b'previous artifact')
        self.assertFalse(any(c.args[0][:4] == ['docker', 'buildx', 'imagetools', 'create'] for c in calls))

    def test_initial_publication_creates_canonical(self):
        registry = FakeRegistry()
        self.publish(registry)
        self.assertEqual(registry.canonical, RAW)

    def test_existing_candidate_never_overwritten(self):
        with patch.object(publisher.subprocess, 'run') as run:
            with self.assertRaises(AssertionError):
                publisher.publish(SOURCE, '123', '2', FakeRegistry(candidate=b'existing'))
            run.assert_not_called()

    def check_ci(self, event='push', **changes):
        run = dict(head_sha=SOURCE, path='.github/workflows/ci.yml', name='ARM64 image',
                   conclusion='success', event=event, id=123, run_attempt=2)
        run.update(changes)
        return run

    def test_manual_and_push_candidates_are_promotable(self):
        for event in ['push', 'workflow_dispatch']:
            with self.subTest(event=event), patch.object(promoter, 'fetch', return_value=json.dumps(self.check_ci(event)).encode()) as fetch:
                promoter.verify_ci(SOURCE, CANDIDATE, {})
                self.assertTrue(fetch.call_args.args[0].endswith('/123/attempts/2'))

    def test_wrong_attempt_source_event_or_status_rejected(self):
        for changes in [dict(run_attempt=1), dict(head_sha='c' * 40), dict(event='pull_request'), dict(conclusion='failure')]:
            with self.subTest(changes=changes), patch.object(promoter, 'fetch', return_value=json.dumps(self.check_ci(**changes)).encode()):
                with self.assertRaises(AssertionError):
                    promoter.verify_ci(SOURCE, CANDIDATE, {})

    def test_historical_sha_candidate_still_supported(self):
        with patch.object(promoter, 'fetch', return_value=json.dumps({'workflow_runs': [self.check_ci()]}).encode()):
            promoter.verify_ci(SOURCE, CANONICAL, {})

    def test_different_source_tag_rejected_before_lookup(self):
        with patch.object(promoter, 'fetch') as fetch:
            with self.assertRaises(AssertionError):
                promoter.verify_ci(SOURCE, 'sha-' + 'c' * 40, {})
            fetch.assert_not_called()


if __name__ == '__main__':
    unittest.main()
