/* percpu_stubs.c - Satisfies linker references to per-cpu variables from
 * kernel inline functions compiled into test objects. Kernel headers declare
 * these with __seg_gs (DECLARE_PER_CPU_CACHE_HOT), but on x86-64 user-space
 * the GS base is 0, so __seg_gs access is equivalent to a plain dereference.
 * This file must NOT include any kernel headers to avoid the GCC 14
 * "conflicting named address spaces" error that would arise from defining
 * them alongside an extern __seg_gs declaration of the same name.
 */
int __preempt_count;
int cpu_number;

/* Helpers so mock.c can access __preempt_count without using that name
 * (which mock.h redefines as mock_preempt_count). These must stay in this
 * file where no kernel headers are present.
 */
int percpu_stubs_get_preempt_count(void) { return __preempt_count; }
int percpu_stubs_drain_preempt(void)
{
	if (__preempt_count > 0) { __preempt_count--; return 1; }
	return 0;
}
void percpu_stubs_reset_preempt(void) { __preempt_count = 0; }

/* Keep cpu_number in sync with mock_cpu_number.  Production timetrace code
 * reads cpu_number directly (no mock.h #define in scope), so it always sees
 * this stub variable.  Call percpu_stubs_set_cpu() from mock.c wherever
 * mock_cpu_number changes.
 */
void percpu_stubs_set_cpu(int n) { cpu_number = n; }
