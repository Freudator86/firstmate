exec(open('.live-lint-check/phase2.py').read().split("run('deadline-live'")[0])
(scratch/'growth.sh').write_text('#!/bin/bash\nx=initial\n'+''.join('x="${x}value%d"\n'%i for i in range(10000))+'printf "%s\\n" "$x"\n')
run('deadline-final',{'FM_LINT_ROOT_SECONDS':'1','FM_LINT_ROOT_MEMORY_KIB':'524288'},['growth.sh'])
inspect('deadline-final');sentinel.terminate();sentinel.wait()
