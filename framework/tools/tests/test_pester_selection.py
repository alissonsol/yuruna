# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 4225ce48-33bc-4629-9426-f9dfef222f70
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[3]

class PesterSelection(unittest.TestCase):

    def test_worker_selects_six_and_rejects_five_only(self):
        module_path = subprocess.check_output(['pwsh', '-NoProfile', '-Command', '$env:PSModulePath'], text=True).strip()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            five = root / 'Pester/5.99.0'
            five.mkdir(parents=True)
            (five / 'Pester.psd1').write_text("@{RootModule='Pester.psm1';ModuleVersion='5.99.0';GUID='9456807e-216a-4b8b-9ed1-95f0671b9358'}")
            (five / 'Pester.psm1').write_text("throw 'Pester 5 must not load'")
            suite = root / 'fixture.ps1'
            suite.write_text("Describe 'native fixture' { It 'passes' { 1 | Should -Be 1 } }")
            result = root / 'result.xml'
            command = ['pwsh', '-NoProfile', '-File', str(ROOT / 'framework/tools/Invoke-SingleTestSuite.ps1'), '-Suite', str(suite), '-Xml', str(result)]
            run = subprocess.run(command, env={**os.environ, 'PSModulePath': str(root) + os.pathsep + module_path}, capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertTrue(result.exists())
            result.unlink()
            expression = f"$env:PSModulePath='{root}'; & '{ROOT}/framework/tools/Invoke-SingleTestSuite.ps1' -Suite '{suite}' -Xml '{result}'; exit $LASTEXITCODE"
            run = subprocess.run(['pwsh', '-NoProfile', '-Command', expression], capture_output=True, text=True)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn('Pester 6.x is required', run.stdout + run.stderr)
            self.assertFalse(result.exists())
if __name__ == '__main__':
    unittest.main()
