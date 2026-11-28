#!/usr/bin/python3
"""Qualification: failure retains output and wrong-host capture cannot progress."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import unittest

spec=importlib.util.spec_from_file_location('baseline',Path(__file__).resolve().parents[1]/'scripts/inspect-local-zone-baseline.py')
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class Baseline(unittest.TestCase):
    def test_failed_native_command_retains_both_streams_and_status(self):
        output=io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(ValueError):
            module.command(['/usr/bin/python3','-c','import sys; print("partial"); print("failure",file=sys.stderr); sys.exit(7)'])
        row=json.loads(output.getvalue())['value']
        self.assertEqual(row['status'],7)
        self.assertEqual(row['stdout'],'partial\n')
        self.assertEqual(row['stderr'],'failure\n')

    def test_wrong_identity_stops_before_configuration_read(self):
        class NoReads:
            def config_graph(self):
                raise AssertionError('configuration must not be read')
        output=io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(ValueError):
            module.collect(NoReads(),'unapproved-host')
        self.assertEqual(json.loads(output.getvalue())['kind'],'identity')


if __name__=='__main__':
    unittest.main()
