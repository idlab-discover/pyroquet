"""Portable, fail-closed release qualification; development tooling only.

Each invocation retains commands, output, resource usage and source identity in a
new ignored evidence directory. Large qualification requires ordinary checks for
exactly the same source/environment identity. Limitations are never passes.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PYTHON = ROOT / 'build/oracle-uv/bin/python'
PINNED = {
    'mojo-compiler': ('1.3.0', 'release'),
    'max-core': ('26.8.0', 'release'),
    'numojo': ('0.12.0', 'mojo130_b377ba1_2'),
    'mojo-snappy': ('0.2.1', 'mojo130_1'),
    'mojo-flywheel': ('0.1.0', 'mojo130_2'),
}


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def git(*args, cwd=ROOT):
    return subprocess.check_output(['git', *args], cwd=cwd, text=True).strip()


def io_uring_package(prefix):
    """Identify the installed build of the recipe that Flywheel's submodule pins."""
    recipe = (ROOT / 'deps/flywheel/deps/io_uring/conda.recipe/recipe.yaml').read_text()
    version = re.search(r'^  version: "([^"]+)"$', recipe, re.MULTILINE)[1]
    records = list((prefix / 'conda-meta').glob('mojo-io-uring-*.json'))
    if len(records) != 1:
        raise RuntimeError(f'mojo-io-uring: expected one installed package, got {records}')
    meta = json.loads(records[0].read_text())
    if meta['version'] != version:
        raise RuntimeError(f"mojo-io-uring: installed {meta['version']}, but the submodule has {version}")
    return {key: meta.get(key) for key in ('version', 'build', 'url', 'sha256')}


def submodules():
    """Return each nested commit, which must be the one its parent pins."""
    commits = {}
    for line in subprocess.check_output(['git', 'submodule', 'status', '--recursive'], cwd=ROOT, text=True).splitlines():
        if line[0] != ' ':
            raise RuntimeError('Submodule is missing or not at its pinned commit: ' + line)
        commit, path = line.split()[:2]
        commits[path] = commit
    if 'deps/flywheel/deps/io_uring' not in commits:
        raise RuntimeError('The nested io_uring submodule is missing')
    return commits


def identity():
    if platform.system() != 'Linux' or platform.machine() != 'x86_64':
        raise RuntimeError('The qualification target is Linux x86-64')
    sources = {}
    for name in git('ls-files').splitlines():
        path = ROOT / name
        if path.is_file():
            sources[name] = digest(path)
    prefix = ROOT / '.pixi/envs/default'
    deps = {}
    for name, (version, build) in PINNED.items():
        record = prefix / 'conda-meta' / f'{name}-{version}-{build}.json'
        if not record.is_file():
            raise RuntimeError(f'{name}: expected installed package {version} {build}')
        meta = json.loads(record.read_text())
        deps[name] = {key: meta[key] for key in ('version', 'build', 'url', 'sha256')}
    deps['mojo-io-uring'] = io_uring_package(prefix)
    versions = {}
    for line in (ROOT / 'tests/oracle-requirements.txt').read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        name, expected = line.split('==')
        actual = importlib.metadata.version(name)
        if actual != expected:
            raise RuntimeError(f'Oracle version mismatch: {name} {actual} != {expected}')
        versions[name] = actual
    runtime = {name: digest(prefix / name) for name in (
        'bin/mojo', 'lib/mojo/std.mojoc', 'lib/mojo/mojo_snappy.mojoc', 'lib/mojo/numojo.mojoc',
        'lib/mojo/io_uring.mojoc',
        'lib/libKGENCompilerRTShared.so', 'lib/libz.so.1', 'lib/libzstd.so.1',
        'lib/libMSupportGlobals.so', 'lib/libAsyncRTRuntimeGlobals.so',
        'lib/libAsyncRTMojoBindings.so',
        'lib/libstdc++.so.6', 'lib/libgcc_s.so.1')}
    for package in sorted((prefix / 'lib/mojo').glob('*.mojoc')):
        runtime[str(package.relative_to(prefix))] = digest(package)
    for library in ('libKGENCompilerRTShared.so', 'libAsyncRTMojoBindings.so'):
        dynamic = subprocess.check_output(['ldd', str(prefix / 'lib' / library)], text=True)
        for line in dynamic.splitlines():
            parts = line.split('=>', 1)[-1].strip().split()
            if parts and parts[0].startswith('/'):
                runtime[parts[0]] = digest(parts[0])
    return {'commit': git('rev-parse', 'HEAD'),
            'dirty': git('status', '--porcelain'), 'sources': sources, 'submodules': submodules(),
            'dependencies': deps, 'runtime': runtime, 'oracles': versions,
            'python': sys.version, 'platform': platform.platform(),
            'compiler': subprocess.check_output(['pixi', 'run', 'mojo', '--version'], cwd=ROOT, text=True).strip()}


def validate_parity(result):
    if result.get('status') not in ('pass', 'with_limitations'):
        raise RuntimeError('Parity report lacks a successful terminal state')
    if result.get('unexpected') != []:
        raise RuntimeError('Parity report lacks an empty unexpected-outcome list')
    engines = result.get('engines', {})
    if set(engines) != {'pyarrow', 'duckdb', 'fastparquet'}:
        raise RuntimeError('Parity report does not cover all three independent readers')
    for name, entry in engines.items():
        if entry.get('status') not in ('pass', 'with_limitations', 'reviewed_limitation'):
            raise RuntimeError('Unreviewed oracle status: ' + name)
        if not isinstance(entry.get('dimensions'), dict):
            raise RuntimeError('Oracle report lacks comparison dimensions: ' + name)
        if entry['status'] != 'pass' and not entry.get('limitations'):
            raise RuntimeError('Oracle nonpass lacks explicit limitations: ' + name)


def verify_artifacts(gate):
    for group in ('binaries', 'packages', 'evidence'):
        for path, sha in gate.report.get(group, {}).items():
            if digest(ROOT / path) != sha:
                raise RuntimeError('A frozen artifact changed: ' + path)
    fixture = gate.report.get('fixture_manifest')
    if fixture:
        manifest_path = Path(fixture['path'])
        if digest(manifest_path) != fixture['sha256']:
            raise RuntimeError('Fixture manifest changed')
        for record in json.loads(manifest_path.read_text())['files']:
            path = manifest_path.parent / record['path']
            if path.stat().st_size != record['bytes'] or digest(path) != record['sha256']:
                raise RuntimeError('A frozen fixture changed: ' + str(path))


class Gate:
    def __init__(self, out, candidate):
        self.out = out
        self.report = {'status': 'running', 'candidate': candidate,
                       'started_utc': datetime.now(timezone.utc).isoformat(),
                       'steps': [], 'limitations': [], 'unexpected': []}
        self.save()

    def save(self):
        (self.out / 'report.json').write_text(json.dumps(self.report, indent=2) + '\n')

    def run(self, name, command, *, env=None):
        index = len(self.report['steps'])
        prefix = self.out / f'{index:03d}-{name}'
        usage = prefix.with_suffix('.usage.json')
        actual = list(map(str, command))
        print(f'[{index:03d}] {name}', flush=True)
        record = {'name': name, 'command': list(map(str, command)), 'cwd': str(ROOT),
                  'stdout': str(prefix.with_suffix('.stdout')), 'stderr': str(prefix.with_suffix('.stderr'))}
        self.report['steps'].append(record)
        self.save()
        with open(record['stdout'], 'wb') as stdout, open(record['stderr'], 'wb') as stderr:
            started = time.perf_counter()
            process = subprocess.Popen(actual, cwd=ROOT, env=env, stdout=stdout, stderr=stderr)
            _, status, resources = os.wait4(process.pid, 0)
            process.returncode = os.waitstatus_to_exitcode(status)
            elapsed = time.perf_counter() - started
        record['returncode'] = process.returncode
        record['resources'] = {'peak_rss_kib': resources.ru_maxrss,
                               'elapsed_seconds': elapsed,
                               'user_seconds': resources.ru_utime,
                               'system_seconds': resources.ru_stime}
        usage.write_text(json.dumps(record['resources'], indent=2) + '\n')
        record['resource_artifact'] = str(usage)
        record['stdout_sha256'] = digest(record['stdout'])
        record['stderr_sha256'] = digest(record['stderr'])
        self.save()
        if process.returncode:
            raise RuntimeError(f'{name} exited {process.returncode}; see {record["stderr"]}')
        return record

    def build(self, source, name, assertion='all'):
        target = self.out / 'bin' / name
        target.parent.mkdir(exist_ok=True)
        self.run('build-' + name, ['pixi', 'run', 'mojo', 'build', '-O3', '-D',
                                  'ASSERT=' + assertion, '-I', 'src', source, '-o', target])
        self.report.setdefault('binaries', {})[str(target)] = digest(target)
        self.save()
        return target


def native_checks(gate):
    corpus_out = gate.out / 'corpus-acquisition'
    gate.run('acquire-golden-corpus', [PYTHON, 'tests/release/corpus.py', '--acquire-only', '--out', corpus_out])
    corpus_report = corpus_out / 'report.json'
    gate.report.setdefault('evidence', {})[str(corpus_report)] = digest(corpus_report)
    gate.run('bootstrap-regressions', [sys.executable, '-m', 'unittest', 'discover', '-s', 'tests/bootstrap', '-p', 'test_*.py'])
    for name in ('nested', 'string', 'enum', 'gzip', 'float16'):
        gate.run('generate-' + name, [PYTHON, f'tests/{name}_fixture_oracle.py', '--generate'])
    for source in sorted((ROOT / 'tests').glob('test_*.mojo')):
        binary = gate.build(str(source.relative_to(ROOT)), source.stem)
        env = dict(os.environ, PYROQUET_EXPECT_READ_METHOD='uring') if source.stem == 'test_read_ahead' else None
        gate.run(source.stem, [binary], env=env)
    # Containers often block io_uring. Every reader must then work with pread.
    fallback = dict(os.environ, PYROQUET_EXPECT_READ_METHOD='pread')
    for name in ('read_ahead', 'parallel', 'numojo', 'pages', 'metadata', 'binary_io', 'string_io',
                 'enum_io', 'nested_read', 'gzip_reads', 'zstd', 'float16'):
        gate.run('without-io_uring-' + name, [PYTHON, 'tests/without_io_uring.py',
                                              gate.out / 'bin' / ('test_' + name)], env=fallback)
    # The acceptance seams also run with language assertions removed.
    for name in ('numeric_mutation', 'boolean_column', 'float16', 'zstd',
                 'packed_validity', 'nullable_dictionary', 'dictionary_gather',
                 'snappy_pages', 'delta', 'publication', 'numeric_write', 'table_write',
                 'parallel', 'read_ahead'):
        binary = gate.build(f'tests/test_{name}.mojo', 'noassert-' + name, 'none')
        gate.run('noassert-' + name, [binary])
    for source in sorted((ROOT / 'tests').glob('check_*ownership.py')):
        gate.run(source.stem, [PYTHON, source])
    for script in ('check_test_failures', 'check_zlib_abi', 'check_gzip_failures',
                   'check_zstd', 'check_snappy_resolution'):
        gate.run(script, [PYTHON, f'tests/{script}.py'])
    gate.run('float16-oracles', [PYTHON, 'tests/float16_fixture_oracle.py', '--verify'])
    for name in ('string', 'enum'):
        gate.run(name + '-writer-oracles', [PYTHON, f'tests/{name}_fixture_oracle.py',
                                          '--verify', gate.out / 'bin' / f'test_{name}_io'])
        report_path = ROOT / f'build/{"strings" if name == "string" else "enums"}/parity.json'
        if not report_path.is_file():
            raise RuntimeError('Missing writer oracle report: ' + str(report_path))
        gate.report.setdefault('evidence', {})[str(report_path)] = digest(report_path)
        records = json.loads(report_path.read_text())
        gate.report.setdefault('writer_oracles', {})[name] = {'report': str(report_path), 'sha256': digest(report_path)}
        for record in records:
            fixture_path = ROOT / record['path']
            gate.report.setdefault('evidence', {})[str(fixture_path)] = digest(fixture_path)
            for engine, outcome in record.get('oracles', {}).items():
                status = outcome.get('status') if isinstance(outcome, dict) else outcome
                if status != 'pass':
                    gate.report['limitations'].append({'suite': name + '-writer-oracles', 'engine': engine,
                                                      'fixture': record['path'], 'outcome': outcome})
    gate.run('numeric-writer-oracles', [PYTHON, 'tests/check_numeric_write.py'])
    numeric_driver = ROOT / 'build/numeric-write-checks/roundtrip'
    gate.report.setdefault('binaries', {})[str(numeric_driver)] = digest(numeric_driver)
    for suffix in ('v1', 'v2', 'snappy-v1', 'snappy-v2'):
        report_path = ROOT / 'build/numeric-write-checks' / suffix / 'results.json'
        record = json.loads(report_path.read_text())
        gate.report.setdefault('evidence', {})[str(report_path)] = digest(report_path)
        gate.report.setdefault('writer_oracles', {})['numeric-' + suffix] = {'report': str(report_path), 'sha256': digest(report_path)}
        gate.report['limitations'].extend(record['oracle_limitations'])
        if record.get('native_files', 0) <= 0:
            raise RuntimeError('No numeric writer outputs compared')
        for fixture_path in report_path.parent.glob('*.parquet'):
            gate.report.setdefault('evidence', {})[str(fixture_path)] = digest(fixture_path)
    gate.run('coverage-regressions', [PYTHON, '-m', 'unittest', 'discover', '-s', 'tests/coverage', '-p', 'test_*.py'])
    for task, artifact in [('package', 'build/pyroquet.mojoc'), ('package-compact', 'build/compact_protocol.mojoc')]:
        gate.run(task, ['pixi', 'run', task])
        gate.report.setdefault('packages', {})[artifact] = digest(ROOT / artifact)
    smoke = gate.out / 'bin/package-smoke'
    gate.run('build-package-consumer', ['pixi', 'run', 'mojo', 'build', '-O3', '-D', 'ASSERT=all',
                                      '-I', 'build', 'tests/release/package_smoke.mojo', '-o', smoke])
    gate.report['binaries'][str(smoke)] = digest(smoke)
    gate.run('package-consumer', [smoke])
    gate.build('examples/mutate_numeric.mojo', 'mutation-example')



def fixtures_and_parity(gate, large, binary=None):
    directory = gate.out / 'fixtures'
    command = [PYTHON, 'tests/release/fixtures.py', '--out', directory]
    if large:
        command.append('--large')
    gate.run('generate-portable-fixtures', command)
    manifest_path = directory / 'manifest.json'
    manifest = json.loads(manifest_path.read_text())
    gate.report['fixture_manifest'] = {'path': str(manifest_path), 'sha256': digest(manifest_path)}
    if binary is None:
        binary = gate.build('tests/release/export.mojo', 'release-export')
    else:
        gate.report.setdefault('binaries', {})[str(binary)] = digest(binary)
    if not large and not gate.report.get('skip_native'):
        writer_out = gate.out / 'native-writer-parity'
        gate.run('native-writer-oracles', [PYTHON, 'tests/release/writer_parity.py',
                                           '--binary', binary, '--out', writer_out])
        writer_report_path = writer_out / 'report.json'
        writer_report = json.loads(writer_report_path.read_text())
        if (writer_report.get('unexpected') != [] or len(writer_report.get('fixtures', [])) != 48
                or writer_report.get('status') not in ('pass', 'with_limitations')):
            raise RuntimeError('Incomplete native writer qualification')
        gate.report.setdefault('evidence', {})[str(writer_report_path)] = digest(writer_report_path)
        gate.report.setdefault('writer_oracles', {})['native-table'] = {'report': str(writer_report_path), 'sha256': digest(writer_report_path)}
        gate.report['limitations'].extend(writer_report['limitations'])
        for record in writer_report['fixtures']:
            validate_parity(record['result'])
            gate.report.setdefault('evidence', {})[record['path']] = record['sha256']
            gate.report['evidence'][record['report']] = record['report_sha256']
        gzip_out = gate.out / 'gzip-writer-parity'
        gate.run('gzip-writer-oracles', [PYTHON, 'tests/release/gzip_writers.py',
                                        '--binary', binary, '--out', gzip_out])
        gzip_report_path = gzip_out / 'report.json'
        gzip_report = json.loads(gzip_report_path.read_text())
        if (gzip_report.get('unexpected') != [] or len(gzip_report.get('fixtures', [])) != 32
                or gzip_report.get('status') not in ('pass', 'with_limitations')):
            raise RuntimeError('Incomplete GZIP writer qualification')
        for record in gzip_report['fixtures']:
            validate_parity(record['result'])
        gate.report.setdefault('writer_oracles', {})['gzip'] = {'report': str(gzip_report_path), 'sha256': digest(gzip_report_path)}
        gate.report['limitations'].extend(gzip_report['limitations'])
        for evidence_directory in (writer_out, gzip_out):
            for evidence_path in evidence_directory.rglob('*'):
                if evidence_path.is_file():
                    gate.report.setdefault('evidence', {})[str(evidence_path)] = digest(evidence_path)
    if not large:
        gate.run('release-regressions', [PYTHON, '-m', 'unittest', 'discover', '-s', 'tests/release', '-p', 'test_*.py'],
                 env=dict(os.environ, PYROQUET_RELEASE_EXPORT=str(binary)))
    selected = [f for f in manifest['files'] if (f['category'] == 'large') == large]
    if large and (len(selected) < 2 or any(f['bytes'] <= 2**30 for f in selected)
                  or not {'flat', 'mixed'} <= {f.get('shape') for f in selected}):
        raise RuntimeError('Large gate requires two structurally different files exceeding 1 GiB on disk')
    gate.report['parity'] = []
    for i, fixture in enumerate(selected):
        path = directory / fixture['path']
        if digest(path) != fixture['sha256'] or path.stat().st_size != fixture['bytes']:
            raise RuntimeError('Fixture identity changed: ' + str(path))
        output = gate.out / 'parity' / str(i)
        budget = fixture['decoded_budget_bytes']
        gate.run(f'parity-{i}', [PYTHON, 'tests/release/parity.py', '--file', path,
                                '--binary', binary, '--out', output, '--budget', str(budget)])
        result_path = output / 'report.json'
        result = json.loads(result_path.read_text())
        validate_parity(result)
        gate.report.setdefault('evidence', {})[str(result_path)] = digest(result_path)
        gate.report['parity'].append({'fixture': fixture, 'report': str(result_path),
                                      'report_sha256': digest(result_path), 'result': result})
        gate.report['limitations'].extend(result.get('limitations', []))
        if result.get('unexpected') or result.get('status') == 'failed':
            raise RuntimeError('Unexpected parity failure: ' + str(result_path))
        if large:
            measurement = gate.run(f'complete-load-{i}', [binary, path, '-', str(budget), '5'])
            timings = [int(line.split()[1]) for line in Path(measurement['stdout']).read_text().splitlines()
                       if line.startswith('TIME ')]
            if len(timings) < 3:
                raise RuntimeError('Large measurement did not produce repeated complete-load samples')
            measurement['load_ns'] = timings
            measurement['minimum_ns'] = min(timings)
            measurement['maximum_ns'] = max(timings)
            gate.save()
    gate.report['exporter'] = str(binary)
    gate.save()
    return binary, selected, directory


def execution_audit(gate, binary, fixture, directory):
    # Trace actual dynamic loading on the tested native path, including lazy codecs.
    codec = fixture['options']['codec']
    library = {2: 'libz.so.1', 6: 'libzstd.so.1'}.get(codec)
    debug = 'libs,bindings' if library else 'libs'
    env = dict(os.environ, LD_DEBUG=debug, PYTHONHOME='/pyroquet-no-python',
               PYTHONPATH='/pyroquet-no-python')
    record = gate.run('native-loader-audit', [binary, directory / fixture['path'], '-',
                                            str(fixture['decoded_budget_bytes'])], env=env)
    loaded = Path(record['stderr']).read_text()
    if 'libpython' in loaded.lower():
        raise RuntimeError('Native execution unexpectedly loaded libpython')
    if library:
        # MAX 26.8 also exports zlib/ZSTD functions. Never pass the selected
        # codec's private state to a different copy in libLLVMSupport.
        bindings = [line for line in loaded.splitlines()
                    if 'binding file ' in line and f'/{library} [' in line.partition(' to ')[0]]
        if not bindings:
            raise RuntimeError(f'No loader binding evidence for {library}')
        for line in bindings:
            if 'libLLVMSupport.so' in line.partition(' to ')[2]:
                raise RuntimeError(f'Codec symbol resolved into LLVM: {line}')
    for tool in ('readelf', 'ldd'):
        args = [tool, '-d', binary] if tool == 'readelf' else [tool, binary]
        step = gate.run('native-' + tool, args)
        if 'libpython' in Path(step['stdout']).read_text().lower():
            raise RuntimeError('Native executable links Python')
    gate.report.setdefault('runtime_audits', []).append({'status': 'pass', 'fixture': fixture['path'], 'codec': fixture['options']['codec'],
        'scope': 'compiled exporter dependencies and actual fixture execution',
        'python_interop': 'NuMojo includes optional interop definitions; no Pyroquet execution uses them'})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--large', action='store_true')
    parser.add_argument('--out', type=Path)
    parser.add_argument('--development', action='store_true', help='Permit dirty source; result is not candidate qualification')
    parser.add_argument('--skip-native', action='store_true', help='Development only; cannot qualify a candidate')
    args = parser.parse_args()
    if args.skip_native and not args.development:
        parser.error('--skip-native requires --development')
    os.environ['LD_LIBRARY_PATH'] = str(ROOT / '.pixi/envs/default/lib')
    candidate = identity()
    if candidate['dirty'] and not args.development:
        raise RuntimeError('Commit the candidate before qualification (or use --development for nonqualifying checks)')
    base = ROOT / 'build/release'
    base.mkdir(parents=True, exist_ok=True)
    out = args.out.resolve() if args.out else Path(tempfile.mkdtemp(prefix='large-' if args.large else 'ordinary-', dir=base))
    out.mkdir(parents=True, exist_ok=True)
    if (out / 'report.json').exists():
        raise RuntimeError('Evidence output already contains a report; choose a fresh directory')
    gate = Gate(out, candidate)
    gate.report['mode'] = 'large' if args.large else 'ordinary'
    gate.report['development'] = args.development
    gate.report['skip_native'] = args.skip_native
    print('Evidence:', out, flush=True)
    try:
        frozen_exporter = None
        if args.large and not args.development:
            prior = json.loads((base / 'ordinary.json').read_text())
            ordinary = json.loads(Path(prior['report']).read_text())
            if ordinary['status'] != 'qualified_with_recorded_nonpasses' or ordinary['candidate'] != candidate:
                raise RuntimeError('Large checks require ordinary qualification of the identical frozen candidate')
            if digest(prior['report']) != prior['sha256']:
                raise RuntimeError('Ordinary qualification report changed')
            gate.report['ordinary_qualification'] = prior
            frozen_exporter = Path(ordinary['exporter'])
            if digest(frozen_exporter) != ordinary['binaries'][str(frozen_exporter)]:
                raise RuntimeError('Ordinary frozen exporter changed')
        if not args.large and not args.skip_native:
            native_checks(gate)
        binary, fixtures, directory = fixtures_and_parity(gate, args.large, frozen_exporter)
        if not args.large:
            gate.run('golden-corpus', [PYTHON, 'tests/release/corpus.py', '--binary', binary, '--out', out / 'corpus'])
            corpus = json.loads((out / 'corpus/report.json').read_text())
            if corpus.get('unexpected') != [] or corpus.get('status') not in ('pass', 'with_limitations'):
                raise RuntimeError('Unexpected golden corpus outcome')
            gate.report['corpus'] = corpus
            gate.report.setdefault('evidence', {})[str(out / 'corpus/report.json')] = digest(out / 'corpus/report.json')
            gate.report['limitations'].extend(corpus.get('limitations', []))
            # Audit each codec path with a nonempty fixture.
            for codec in (0, 1, 2, 6):
                choices = [f for f in fixtures if f.get('rows', 0) and f.get('options', {}).get('codec') == codec]
                if not choices:
                    raise RuntimeError(f'No runtime audit fixture for codec {codec}')
                execution_audit(gate, binary, choices[0], directory)
        if identity() != candidate:
            raise RuntimeError('Source, dependency, compiler or oracle identity changed during qualification')
        verify_artifacts(gate)
        gate.report['status'] = 'development_checks_completed' if args.development else 'qualified_with_recorded_nonpasses'
    except Exception as exc:
        gate.report['status'] = 'failed'
        gate.report['unexpected'].append(repr(exc))
        raise
    finally:
        gate.report['finished_utc'] = datetime.now(timezone.utc).isoformat()
        gate.save()
    if not args.development:
        (base / ('large.json' if args.large else 'ordinary.json')).write_text(json.dumps(
            {'report': str(out / 'report.json'), 'sha256': digest(out / 'report.json')}, indent=2) + '\n')
    print(gate.report['status'], out / 'report.json', flush=True)


if __name__ == '__main__':
    main()
