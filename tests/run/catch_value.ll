declare i64 @quill_begin()
declare void @quill_save(ptr, i64)
declare void @quill_end()
declare void @quill_undo(i64)
declare void @quill_forget(ptr, i64)

define { i64, i16 } @"q.half"(i64 %p.n) {
entry:
  %ret = alloca { i64, i16 }
  %v.n.1 = alloca i64
  store i64 %p.n, ptr %v.n.1
  %t2 = load i64, ptr %v.n.1
  %t3 = srem i64 %t2, 2
  %t4 = icmp ne i64 %t3, 0
  br i1 %t4, label %then5, label %else6
then5:
  %t8 = insertvalue { i64, i16 } zeroinitializer, i16 1, 1
  store { i64, i16 } %t8, ptr %ret
  br label %exit
else6:
  br label %endif7
endif7:
  %t9 = load i64, ptr %v.n.1
  %t10 = sdiv i64 %t9, 2
  %t11 = insertvalue { i64, i16 } zeroinitializer, i64 %t10, 0
  store { i64, i16 } %t11, ptr %ret
  br label %exit
exit:
  %t12 = load { i64, i16 }, ptr %ret
  ret { i64, i16 } %t12
}

define i64 @"q.main"() {
entry:
  %ret = alloca i64
  %v.a.10 = alloca i64
  %v.b.20 = alloca i64
  %mark1 = call i64 @quill_begin()
  %t2 = call { i64, i16 } @"q.half"(i64 100)
  %t3 = extractvalue { i64, i16 } %t2, 1
  %t4 = icmp eq i16 %t3, 0
  br i1 %t4, label %ok5, label %failed6
failed6:
  call void @quill_undo(i64 %mark1)
  br label %after7
ok5:
  call void @quill_end()
  %t8 = extractvalue { i64, i16 } %t2, 0
  br label %after7
after7:
  %t9 = phi i64 [ %t8, %ok5 ], [ 0, %failed6 ]
  store i64 %t9, ptr %v.a.10
  %mark11 = call i64 @quill_begin()
  %t12 = call { i64, i16 } @"q.half"(i64 7)
  %t13 = extractvalue { i64, i16 } %t12, 1
  %t14 = icmp eq i16 %t13, 0
  br i1 %t14, label %ok15, label %failed16
failed16:
  call void @quill_undo(i64 %mark11)
  br label %after17
ok15:
  call void @quill_end()
  %t18 = extractvalue { i64, i16 } %t12, 0
  br label %after17
after17:
  %t19 = phi i64 [ %t18, %ok15 ], [ 7, %failed16 ]
  store i64 %t19, ptr %v.b.20
  %t21 = load i64, ptr %v.a.10
  %t22 = load i64, ptr %v.b.20
  %t23 = add i64 %t21, %t22
  store i64 %t23, ptr %ret
  br label %exit
exit:
  %t24 = load i64, ptr %ret
  ret i64 %t24
}

define i32 @main() {
entry:
  %r = call i64 @"q.main"()
  %c = trunc i64 %r to i32
  ret i32 %c
}
