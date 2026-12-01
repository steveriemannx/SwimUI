// ast_smoke.sw -- construction/dump/identity smoke test for `ast.sw` (M2).
//
// Builds at least one instance of every AST class, populates every field with a
// representative value (including nested children, tuple payloads and
// array-of-node fields), dumps every instance, checks the canonical dump text
// of a nested tree, exercises `ensureNodeId()` uniqueness and `is`/`as?`
// downcasts, and prints the schema.  Exits 0 when everything holds.

import ast

// Report a smoke failure and stop with a non-zero status.
func smokeFail(_ message: String) {
    print("SMOKE FAIL: " + message)
    exit(1)
}

// Assert an equality, reporting `name` on failure.
func smokeExpect(_ actual: String, _ expected: String, _ name: String) {
    if actual != expected {
        print("SMOKE FAIL: " + name)
        print("--- expected ---")
        print(expected)
        print("--- actual ---")
        print(actual)
        print("--- end ---")
        exit(1)
    }
}

@main
struct AstSmoke {
    static func main() {
        // ------------------------------------------------------------------
        // Base and type nodes
        // ------------------------------------------------------------------
        let node = Node()
        node.line = 1
        node.col = 2

        let typeNode = TypeNode()
        typeNode.line = 1
        typeNode.col = 3

        let namedType = NamedType()
        namedType.name = "Int"
        namedType.line = 1
        namedType.col = 4

        let elementType = NamedType()
        elementType.name = "Element"
        elementType.line = 1
        elementType.col = 5
        namedType.args.append(elementType)

        let arrayType = ArrayType()
        arrayType.elem = namedType
        arrayType.line = 2
        arrayType.col = 6

        let dictValueType = NamedType()
        dictValueType.name = "String"
        let dictType = DictType()
        dictType.key = namedType
        dictType.value = dictValueType
        dictType.line = 2
        dictType.col = 7

        let optionalType = OptionalType()
        optionalType.inner = arrayType
        optionalType.line = 2
        optionalType.col = 8

        let tupleElemLabeled = AstTupleElem()
        tupleElemLabeled.label = "first"
        tupleElemLabeled.ty = namedType

        let tupleElemUnlabeled = AstTupleElem()
        tupleElemUnlabeled.ty = dictType

        let tupleType = TupleType()
        tupleType.elements.append(tupleElemLabeled)
        tupleType.elements.append(tupleElemUnlabeled)
        tupleType.line = 2
        tupleType.col = 9

        let funcType = FuncType()
        funcType.params.append(namedType)
        funcType.params.append(arrayType)
        funcType.ret = optionalType
        funcType.line = 2
        funcType.col = 10

        let inoutType = InoutType()
        inoutType.inner = namedType
        inoutType.line = 2
        inoutType.col = 11

        // ------------------------------------------------------------------
        // Expressions
        // ------------------------------------------------------------------
        let expr = Expr()
        expr.line = 3
        expr.col = 1

        let intLit = IntLit()
        intLit.text = "42"
        intLit.line = 3
        intLit.col = 2

        let intLitTwo = IntLit()
        intLitTwo.text = "7"
        intLitTwo.line = 3
        intLitTwo.col = 3

        let floatLit = FloatLit()
        floatLit.text = "3.5"
        floatLit.line = 3
        floatLit.col = 4

        let boolLit = BoolLit()
        boolLit.value = false
        boolLit.line = 3
        boolLit.col = 5

        let ident = Ident()
        ident.name = "value"
        ident.line = 3
        ident.col = 6

        let nilLit = NilLit()
        nilLit.line = 3
        nilLit.col = 7

        let magicLit = MagicLit()
        magicLit.kind = "line"
        magicLit.line = 3
        magicLit.col = 8

        let textPart = AstStringPart()
        textPart.kind = "text"
        textPart.text = "hello \"world\"\t"

        let exprPart = AstStringPart()
        exprPart.kind = "expr"
        exprPart.expr = ident

        let stringLit = StringLit()
        stringLit.parts.append(textPart)
        stringLit.parts.append(exprPart)
        stringLit.line = 3
        stringLit.col = 9

        let selfExpr = SelfExpr()
        selfExpr.line = 3
        selfExpr.col = 10

        let superExpr = SuperExpr()
        superExpr.line = 3
        superExpr.col = 11

        let memberExpr = MemberExpr()
        memberExpr.base = ident
        memberExpr.name = "count"
        memberExpr.optional = true
        memberExpr.line = 3
        memberExpr.col = 12

        let callArg = CallArg()
        callArg.label = "with"
        callArg.expr = ident
        callArg.line = 3
        callArg.col = 13

        let callArgUnlabeled = CallArg()
        callArgUnlabeled.expr = intLit
        callArgUnlabeled.line = 3
        callArgUnlabeled.col = 14

        let callExpr = CallExpr()
        callExpr.callee = ident
        callExpr.args.append(callArg)
        callExpr.args.append(callArgUnlabeled)
        callExpr.generic_args.append(namedType)
        callExpr.line = 3
        callExpr.col = 15

        let subscriptExpr = SubscriptExpr()
        subscriptExpr.base = ident
        subscriptExpr.args.append(callArgUnlabeled)
        subscriptExpr.optional = false
        subscriptExpr.line = 3
        subscriptExpr.col = 16

        let binaryExpr = BinaryExpr()
        binaryExpr.op = "+"
        binaryExpr.left = ident
        binaryExpr.right = intLit
        binaryExpr.line = 3
        binaryExpr.col = 17

        let unaryExpr = UnaryExpr()
        unaryExpr.op = "-"
        unaryExpr.operand = intLitTwo
        unaryExpr.line = 3
        unaryExpr.col = 18

        let ternaryExpr = TernaryExpr()
        ternaryExpr.cond = boolLit
        ternaryExpr.then_expr = ident
        ternaryExpr.else_expr = nilLit
        ternaryExpr.line = 3
        ternaryExpr.col = 19

        let forceExpr = ForceExpr()
        forceExpr.operand = ident
        forceExpr.line = 3
        forceExpr.col = 20

        let closureParam = ClosureParam()
        closureParam.name = "item"
        closureParam.ty = namedType
        closureParam.line = 3
        closureParam.col = 21

        let closureExpr = ClosureExpr()
        closureExpr.params.append(closureParam)
        closureExpr.ret_type = namedType
        closureExpr.implicit_return = true
        closureExpr.uses_implicit_params = false
        closureExpr.has_signature = true
        closureExpr.line = 3
        closureExpr.col = 22
        callExpr.trailing_closure = closureExpr

        let arrayLit = ArrayLit()
        arrayLit.items.append(intLit)
        arrayLit.items.append(ident)
        arrayLit.line = 3
        arrayLit.col = 23

        let dictPair = AstDictPair()
        dictPair.key = ident
        dictPair.value = intLit

        let dictLit = DictLit()
        dictLit.pairs.append(dictPair)
        dictLit.line = 3
        dictLit.col = 24

        let tupleItemLabeled = AstTupleLitItem()
        tupleItemLabeled.label = "x"
        tupleItemLabeled.expr = ident

        let tupleItemUnlabeled = AstTupleLitItem()
        tupleItemUnlabeled.expr = intLit

        let tupleLit = TupleLit()
        tupleLit.items.append(tupleItemLabeled)
        tupleLit.items.append(tupleItemUnlabeled)
        tupleLit.line = 3
        tupleLit.col = 25

        let castExpr = CastExpr()
        castExpr.expr = ident
        castExpr.ty = namedType
        castExpr.mode = "as?"
        castExpr.line = 3
        castExpr.col = 26

        let typeCheckExpr = TypeCheckExpr()
        typeCheckExpr.expr = ident
        typeCheckExpr.ty = namedType
        typeCheckExpr.line = 3
        typeCheckExpr.col = 27

        let tryExpr = TryExpr()
        tryExpr.mode = "try?"
        tryExpr.expr = ident
        tryExpr.line = 3
        tryExpr.col = 28

        let genericRefExpr = GenericRefExpr()
        genericRefExpr.name = "Box"
        genericRefExpr.args.append(namedType)
        genericRefExpr.line = 3
        genericRefExpr.col = 29

        let caseRefExpr = CaseRefExpr()
        caseRefExpr.name = ".north"
        caseRefExpr.args.append(callArg)
        caseRefExpr.line = 3
        caseRefExpr.col = 30

        let assignExpr = AssignExpr()
        assignExpr.target = ident
        assignExpr.op = "+="
        assignExpr.value = intLit
        assignExpr.line = 3
        assignExpr.col = 31

        // ------------------------------------------------------------------
        // Patterns
        // ------------------------------------------------------------------
        let pattern = Pattern()
        pattern.line = 4
        pattern.col = 1

        let wildcardPattern = WildcardPattern()
        wildcardPattern.line = 4
        wildcardPattern.col = 2

        let literalPattern = LiteralPattern()
        literalPattern.expr = intLit
        literalPattern.line = 4
        literalPattern.col = 3

        let rangePattern = RangePattern()
        rangePattern.low = intLit
        rangePattern.high = intLitTwo
        rangePattern.closed = false
        rangePattern.line = 4
        rangePattern.col = 4

        let isPattern = IsPattern()
        isPattern.ty = namedType
        isPattern.line = 4
        isPattern.col = 5

        let bindingPattern = BindingPattern()
        bindingPattern.kind = "var"
        bindingPattern.name = "unwrapped"
        bindingPattern.optional_unwrap = true
        bindingPattern.line = 4
        bindingPattern.col = 6

        let caseBinding = AstCaseBinding()
        caseBinding.label = "radius"
        caseBinding.name = "r"
        caseBinding.kind = "let"

        let enumCasePattern = EnumCasePattern()
        enumCasePattern.case_name = ".circle"
        enumCasePattern.bindings.append(caseBinding)
        enumCasePattern.has_parens = true
        enumCasePattern.optional_unwrap = false
        enumCasePattern.line = 4
        enumCasePattern.col = 7

        // ------------------------------------------------------------------
        // Conditions
        // ------------------------------------------------------------------
        let condBinding = CondBinding()
        condBinding.kind = "var"
        condBinding.name = "unwrapped"
        condBinding.expr = ident
        condBinding.line = 4
        condBinding.col = 8

        let condExpr = CondExpr()
        condExpr.expr = boolLit
        condExpr.line = 4
        condExpr.col = 9

        let caseCond = CaseCond()
        caseCond.pattern = literalPattern
        caseCond.expr = ident
        caseCond.line = 4
        caseCond.col = 10

        // ------------------------------------------------------------------
        // Statements
        // ------------------------------------------------------------------
        let stmt = Stmt()
        stmt.line = 5
        stmt.col = 1

        let exprStmt = ExprStmt()
        exprStmt.expr = binaryExpr
        exprStmt.line = 5
        exprStmt.col = 2

        let varStmt = VarStmt()
        varStmt.name = "count"
        varStmt.is_let = false
        varStmt.ty = namedType
        varStmt.`init` = intLit
        varStmt.names.append("left")
        varStmt.names.append("right")
        varStmt.line = 5
        varStmt.col = 3

        let returnStmt = ReturnStmt()
        returnStmt.expr = ident
        returnStmt.line = 5
        returnStmt.col = 4

        let ifStmt = IfStmt()
        ifStmt.conditions.append(condBinding)
        ifStmt.conditions.append(condExpr)
        ifStmt.then_body.append(exprStmt)
        ifStmt.else_body.append(returnStmt)
        ifStmt.line = 5
        ifStmt.col = 5

        let guardStmt = GuardStmt()
        guardStmt.conditions.append(condExpr)
        guardStmt.else_body.append(returnStmt)
        guardStmt.line = 5
        guardStmt.col = 6

        let whileStmt = WhileStmt()
        whileStmt.conditions.append(condExpr)
        whileStmt.body.append(exprStmt)
        whileStmt.line = 5
        whileStmt.col = 7

        let repeatStmt = RepeatStmt()
        repeatStmt.body.append(exprStmt)
        repeatStmt.condition = boolLit
        repeatStmt.line = 5
        repeatStmt.col = 8

        let forStmt = ForStmt()
        forStmt.names.append("i")
        forStmt.where_cond = boolLit
        forStmt.body.append(exprStmt)
        forStmt.pattern = bindingPattern
        forStmt.line = 5
        forStmt.col = 9

        let caseClause = CaseClause()
        caseClause.patterns.append(literalPattern)
        caseClause.patterns.append(wildcardPattern)
        caseClause.where_cond = boolLit
        caseClause.body.append(exprStmt)
        caseClause.is_default = false
        caseClause.line = 5
        caseClause.col = 10

        let switchStmt = SwitchStmt()
        switchStmt.subject = ident
        switchStmt.cases.append(caseClause)
        switchStmt.line = 5
        switchStmt.col = 11

        let breakStmt = BreakStmt()
        breakStmt.label = "outer"
        breakStmt.line = 5
        breakStmt.col = 12

        let continueStmt = ContinueStmt()
        continueStmt.label = "outer"
        continueStmt.line = 5
        continueStmt.col = 13

        let fallthroughStmt = FallthroughStmt()
        fallthroughStmt.line = 5
        fallthroughStmt.col = 14

        let throwStmt = ThrowStmt()
        throwStmt.expr = ident
        throwStmt.line = 5
        throwStmt.col = 15

        let deferStmt = DeferStmt()
        deferStmt.body.append(exprStmt)
        deferStmt.line = 5
        deferStmt.col = 16

        let catchClause = CatchClause()
        catchClause.patterns.append(namedType)
        catchClause.patterns.append(enumCasePattern)
        catchClause.name = "error"
        catchClause.body.append(exprStmt)
        catchClause.is_default = false
        catchClause.line = 5
        catchClause.col = 17

        let doStmt = DoStmt()
        doStmt.body.append(exprStmt)
        doStmt.catches.append(catchClause)
        doStmt.line = 5
        doStmt.col = 18

        let labeledStmt = LabeledStmt()
        labeledStmt.label = "loop"
        labeledStmt.stmt = whileStmt
        labeledStmt.line = 5
        labeledStmt.col = 19

        // Keep the two statement lists used by the closure/switch trees from
        // being empty: closure body is a single implicit-return expression.
        closureExpr.body.append(returnStmt)
        forStmt.iterable = intLit

        // ------------------------------------------------------------------
        // Declarations
        // ------------------------------------------------------------------
        let decl = Decl()
        decl.line = 6
        decl.col = 1

        let declWithModifiers = Decl()
        declWithModifiers.modifiers.append("public")
        declWithModifiers.attributes.append("discardableResult")
        declWithModifiers.line = 6
        declWithModifiers.col = 2

        let param = Param()
        param.label = "value"
        param.name = "value"
        param.ty = namedType
        param.`default` = intLit
        param.is_inout = false
        param.is_variadic = true
        param.line = 6
        param.col = 3

        let genericParam = AstGenericParam()
        genericParam.name = "T"
        genericParam.constraints.append("Comparable")

        let importDecl = ImportDecl()
        importDecl.path = "Foundation"
        importDecl.line = 6
        importDecl.col = 4

        let typeAliasDecl = TypeAliasDecl()
        typeAliasDecl.name = "Callback"
        typeAliasDecl.generic_params.append(genericParam)
        typeAliasDecl.ty = funcType
        typeAliasDecl.line = 6
        typeAliasDecl.col = 5

        let funcDecl = FuncDecl()
        funcDecl.name = "add"
        funcDecl.generic_params.append(genericParam)
        funcDecl.params.append(param)
        funcDecl.ret = namedType
        funcDecl.body.append(returnStmt)
        funcDecl.is_operator = false
        funcDecl.fixity = nil
        funcDecl.line = 6
        funcDecl.col = 6

        // `owner` back-references are `AstOwner?` (types.sw will subclass it);
        // exercise the non-nil rendering once.
        let owner = AstOwner()
        if owner.dumpValue() != "<owner>" {
            smokeFail("AstOwner default rendering changed")
        }
        funcDecl.owner = owner

        let operatorDecl = OperatorDecl()
        operatorDecl.fixity = "infix"
        operatorDecl.symbol = "+++"
        operatorDecl.precedence_group = "AdditionPrecedence"
        operatorDecl.line = 6
        operatorDecl.col = 7

        let precedenceGroupDecl = PrecedenceGroupDecl()
        precedenceGroupDecl.name = "ForwardApplication"
        precedenceGroupDecl.associativity = "left"
        precedenceGroupDecl.higher_than.append("AdditionPrecedence")
        precedenceGroupDecl.lower_than.append("MultiplicationPrecedence")
        precedenceGroupDecl.assignment = true
        precedenceGroupDecl.line = 6
        precedenceGroupDecl.col = 8

        let postfixExpr = PostfixExpr()
        postfixExpr.op = "++"
        postfixExpr.operand = ident
        postfixExpr.line = 6
        postfixExpr.col = 9

        let initDecl = InitDecl()
        initDecl.params.append(param)
        initDecl.body.append(exprStmt)
        initDecl.failable = true
        initDecl.failable_mode = "?"
        initDecl.line = 6
        initDecl.col = 10

        let deinitDecl = DeinitDecl()
        deinitDecl.body.append(exprStmt)
        deinitDecl.line = 6
        deinitDecl.col = 11

        let accessorDecl = AccessorDecl()
        accessorDecl.kind = "didSet"
        accessorDecl.body.append(exprStmt)
        accessorDecl.param = "oldValue"
        accessorDecl.line = 6
        accessorDecl.col = 12

        let accessorDeclTwo = AccessorDecl()
        accessorDeclTwo.kind = "get"
        accessorDeclTwo.body.append(returnStmt)
        accessorDeclTwo.line = 6
        accessorDeclTwo.col = 13

        let varDecl = VarDecl()
        varDecl.name = "value"
        varDecl.is_let = true
        varDecl.ty = namedType
        varDecl.`init` = intLit
        varDecl.accessors.append(accessorDeclTwo)
        varDecl.property_observers.append(accessorDecl)
        varDecl.line = 6
        varDecl.col = 14

        let subscriptDecl = SubscriptDecl()
        subscriptDecl.params.append(param)
        subscriptDecl.ret = namedType
        subscriptDecl.accessors.append(accessorDeclTwo)
        subscriptDecl.line = 6
        subscriptDecl.col = 15

        let enumCase = EnumCase()
        enumCase.name = "north"
        enumCase.assoc_params.append(param)
        enumCase.raw_value = intLit
        enumCase.line = 6
        enumCase.col = 16

        let structDecl = StructDecl()
        structDecl.name = "Point"
        structDecl.generic_params.append(genericParam)
        structDecl.conformances.append("Equatable")
        structDecl.members.append(varDecl)
        structDecl.members.append(funcDecl)
        structDecl.is_extension = false
        structDecl.line = 6
        structDecl.col = 17

        let classDecl = ClassDecl()
        classDecl.name = "Animal"
        classDecl.superclass = "Base"
        classDecl.conformances.append("Error")
        classDecl.members.append(funcDecl)
        classDecl.line = 6
        classDecl.col = 18

        let enumDecl = EnumDecl()
        enumDecl.name = "Direction"
        enumDecl.raw_type = namedType
        enumDecl.conformances.append("Int")
        enumDecl.cases.append(enumCase)
        enumDecl.members.append(funcDecl)
        enumDecl.line = 6
        enumDecl.col = 19

        let protocolDecl = ProtocolDecl()
        protocolDecl.name = "Shape"
        protocolDecl.inherits.append("Equatable")
        protocolDecl.members.append(funcDecl)
        protocolDecl.line = 6
        protocolDecl.col = 20

        let extensionDecl = ExtensionDecl()
        extensionDecl.target = namedType
        extensionDecl.conformances.append("CustomStringConvertible")
        extensionDecl.members.append(funcDecl)
        extensionDecl.line = 6
        extensionDecl.col = 21

        let module = Module()
        module.decls.append(funcDecl)
        module.decls.append(structDecl)
        module.statements.append(exprStmt)
        module.top_items.append(funcDecl)
        module.top_items.append(exprStmt)
        module.filename = "smoke.sw"
        module.line = 6
        module.col = 22

        // ------------------------------------------------------------------
        // Every class is instantiated and dumped
        // ------------------------------------------------------------------
        var every: [Node] = []
        every.append(node)
        every.append(typeNode)
        every.append(namedType)
        every.append(arrayType)
        every.append(dictType)
        every.append(optionalType)
        every.append(tupleType)
        every.append(funcType)
        every.append(inoutType)
        every.append(expr)
        every.append(intLit)
        every.append(floatLit)
        every.append(boolLit)
        every.append(stringLit)
        every.append(nilLit)
        every.append(magicLit)
        every.append(ident)
        every.append(selfExpr)
        every.append(superExpr)
        every.append(memberExpr)
        every.append(callArg)
        every.append(callExpr)
        every.append(subscriptExpr)
        every.append(binaryExpr)
        every.append(unaryExpr)
        every.append(ternaryExpr)
        every.append(forceExpr)
        every.append(closureParam)
        every.append(closureExpr)
        every.append(arrayLit)
        every.append(dictLit)
        every.append(tupleLit)
        every.append(castExpr)
        every.append(typeCheckExpr)
        every.append(tryExpr)
        every.append(genericRefExpr)
        every.append(caseRefExpr)
        every.append(assignExpr)
        every.append(pattern)
        every.append(wildcardPattern)
        every.append(literalPattern)
        every.append(rangePattern)
        every.append(isPattern)
        every.append(bindingPattern)
        every.append(enumCasePattern)
        every.append(condBinding)
        every.append(condExpr)
        every.append(caseCond)
        every.append(stmt)
        every.append(exprStmt)
        every.append(varStmt)
        every.append(ifStmt)
        every.append(guardStmt)
        every.append(whileStmt)
        every.append(repeatStmt)
        every.append(forStmt)
        every.append(caseClause)
        every.append(switchStmt)
        every.append(returnStmt)
        every.append(breakStmt)
        every.append(continueStmt)
        every.append(fallthroughStmt)
        every.append(throwStmt)
        every.append(deferStmt)
        every.append(doStmt)
        every.append(catchClause)
        every.append(labeledStmt)
        every.append(decl)
        every.append(declWithModifiers)
        every.append(param)
        every.append(importDecl)
        every.append(typeAliasDecl)
        every.append(funcDecl)
        every.append(operatorDecl)
        every.append(precedenceGroupDecl)
        every.append(postfixExpr)
        every.append(initDecl)
        every.append(deinitDecl)
        every.append(accessorDecl)
        every.append(varDecl)
        every.append(subscriptDecl)
        every.append(enumCase)
        every.append(structDecl)
        every.append(classDecl)
        every.append(enumDecl)
        every.append(protocolDecl)
        every.append(extensionDecl)
        every.append(module)

        if every.count < 87 {
            smokeFail("expected at least 87 node instances, got " +
                      String(every.count))
        }

        var dumpedBytes = 0
        for item in every {
            let text = item.dump()
            if text.isEmpty {
                smokeFail("empty dump for " + item.kindName())
            }
            dumpedBytes += text.count
        }
        print("dumped " + String(every.count) + " nodes, " +
              String(dumpedBytes) + " bytes")

        // ------------------------------------------------------------------
        // Canonical dump text of a nested tree
        // ------------------------------------------------------------------
        let treeIdent = Ident()
        treeIdent.name = "value"
        treeIdent.line = 1
        treeIdent.col = 5

        let treeInt = IntLit()
        treeInt.text = "1"
        treeInt.line = 1
        treeInt.col = 13

        let treeBinary = BinaryExpr()
        treeBinary.op = "+"
        treeBinary.left = treeIdent
        treeBinary.right = treeInt
        treeBinary.line = 1
        treeBinary.col = 7

        smokeExpect(treeBinary.dump(),
                    "BinaryExpr(line=1, col=7,\n" +
                    "  op=\"+\",\n" +
                    "  left=Ident(line=1, col=5,\n" +
                    "    name=\"value\"),\n" +
                    "  right=IntLit(line=1, col=13,\n" +
                    "    text=\"1\"))",
                    "nested BinaryExpr dump")

        if treeBinary.dump() != treeBinary.dump() {
            smokeFail("dump is not deterministic")
        }
        let beforeIds = treeBinary.dump()
        treeBinary.ensureNodeId()
        if beforeIds != treeBinary.dump() {
            smokeFail("nodeId leaked into the dump")
        }

        let treeStmt = ExprStmt()
        treeStmt.expr = treeBinary
        treeStmt.line = 1
        treeStmt.col = 1

        let treeModule = Module()
        treeModule.filename = "tree.sw"
        treeModule.statements.append(treeStmt)
        treeModule.top_items.append(treeStmt)

        smokeExpect(treeModule.dump(),
                    "Module(line=0, col=0,\n" +
                    "  decls=[],\n" +
                    "  statements=[\n" +
                    "    ExprStmt(line=1, col=1,\n" +
                    "      expr=BinaryExpr(line=1, col=7,\n" +
                    "        op=\"+\",\n" +
                    "        left=Ident(line=1, col=5,\n" +
                    "          name=\"value\"),\n" +
                    "        right=IntLit(line=1, col=13,\n" +
                    "          text=\"1\")))\n" +
                    "  ],\n" +
                    "  top_items=[\n" +
                    "    ExprStmt(line=1, col=1,\n" +
                    "      expr=BinaryExpr(line=1, col=7,\n" +
                    "        op=\"+\",\n" +
                    "        left=Ident(line=1, col=5,\n" +
                    "          name=\"value\"),\n" +
                    "        right=IntLit(line=1, col=13,\n" +
                    "          text=\"1\")))\n" +
                    "  ],\n" +
                    "  filename=\"tree.sw\")",
                    "nested Module dump")
        print(treeModule.dump())

        // Escaping: `"`, `\`, tab and non-ASCII bytes become the canonical
        // byte-wise escapes; printable ASCII stays verbatim.
        let quoteLit = StringLit()
        let quotePart = AstStringPart()
        quotePart.text = "a\"b\\c\td"
        quoteLit.parts.append(quotePart)
        smokeExpect(quoteLit.dump(),
                    "StringLit(line=0, col=0,\n" +
                    "  parts=[\n" +
                    "    (\"text\", \"a\"b\\x5Cc\\x09d\")\n" +
                    "  ])",
                    "string escape dump")

        // ------------------------------------------------------------------
        // Node identity
        // ------------------------------------------------------------------
        var identityNodes: [Node] = []
        identityNodes.append(Ident())
        identityNodes.append(IntLit())
        identityNodes.append(StringLit())
        identityNodes.append(CaseClause())
        identityNodes.append(Module())

        var seenIds: [Int] = []
        for item in identityNodes {
            let id = item.ensureNodeId()
            if id <= 0 {
                smokeFail("ensureNodeId returned a non-positive id")
            }
            if item.nodeId != id {
                smokeFail("nodeId field does not match ensureNodeId")
            }
            for seen in seenIds {
                if seen == id {
                    smokeFail("duplicate node id " + String(id))
                }
            }
            seenIds.append(id)
        }
        if identityNodes[0].ensureNodeId() != seenIds[0] {
            smokeFail("ensureNodeId is not idempotent")
        }
        if nextNodeId() <= seenIds[seenIds.count - 1] {
            smokeFail("nextNodeId did not advance past assigned ids")
        }
        print("node ids unique: " + String(seenIds.count))

        // ------------------------------------------------------------------
        // is / as? downcasts on the hierarchy
        // ------------------------------------------------------------------
        let hierarchyExpr: Expr = treeBinary
        if !(hierarchyExpr is BinaryExpr) {
            smokeFail("Expr value is not a BinaryExpr")
        }
        if hierarchyExpr is Ident {
            smokeFail("BinaryExpr matched Ident")
        }
        if let downcast = hierarchyExpr as? BinaryExpr {
            if downcast.op != "+" {
                smokeFail("downcast lost the op field")
            }
        } else {
            smokeFail("as? BinaryExpr returned nil")
        }
        let wrongCast = hierarchyExpr as? Ident
        if wrongCast != nil {
            smokeFail("as? Ident returned a value")
        }

        let hierarchyStmt: Node = treeStmt
        if !(hierarchyStmt is Stmt) {
            smokeFail("ExprStmt is not a Stmt")
        }
        if !(hierarchyStmt is ExprStmt) {
            smokeFail("ExprStmt is not an ExprStmt")
        }
        let wrongStmtCast = hierarchyStmt as? Expr
        if wrongStmtCast != nil {
            smokeFail("ExprStmt downcast to Expr")
        }
        if let asExpr = hierarchyStmt as? ExprStmt {
            if asExpr.expr == nil {
                smokeFail("downcast lost the expression")
            }
        } else {
            smokeFail("as? ExprStmt returned nil")
        }
        if !(treeModule is Node) {
            smokeFail("Module is not a Node")
        }
        print("downcasts ok")

        // ------------------------------------------------------------------
        // Schema
        // ------------------------------------------------------------------
        let schema = astSchemaLines()
        if schema.count < 85 {
            smokeFail("schema has only " + String(schema.count) + " lines")
        }
        for line in schema {
            if !line.contains(":") {
                smokeFail("schema line without a colon: " + line)
            }
            print(line)
        }

        print("AST SMOKE OK: " + String(schema.count) + " classes")
    }
}
