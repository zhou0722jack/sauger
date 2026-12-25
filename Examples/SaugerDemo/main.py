name = input('请输入昵称 > ')
with open('message.txt', 'w', encoding='utf-8') as report:
    report.write('欢迎，' + name + '！\n')
print('已生成 message.txt')
